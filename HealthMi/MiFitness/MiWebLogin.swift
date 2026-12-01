import Foundation

/// 小米网页登录的常量与 Cookie 提取逻辑。
///
/// 登录页与 `MiSessionClient.login` 使用相同的 SID，用户在小米官方页面完成
/// 登录（含验证码/短信二次验证）后，`account.xiaomi.com` 域会下发 `userId`、
/// `passToken` 等 Cookie；这里只负责从 WebView 的 Cookie 里挑出这两个值，
/// 之后继续走既有的 token → 会话交换链路。
enum MiWebLogin {
    /// 小米官方登录页（`_json=true` 与 `MiSessionClient.login` 保持一致）。
    static let loginURL = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=miothealth")!

    /// 登录成功后需要捕获的两个 Cookie 名。
    static let userIdCookie = "userId"
    static let passTokenCookie = "passToken"

    /// 从 WebView 的 Cookie 中提取 `userId` + `passToken`。
    /// - Parameter cookies: `WKHTTPCookieStore.getAllCookies()` 返回的全部 Cookie。
    /// - Returns: 两个值都存在且非空时返回，否则返回 `nil`（尚未登录成功）。
    static func credentials(from cookies: [HTTPCookie]) -> (userId: String, passToken: String)? {
        let values = Dictionary(
            cookies
                .filter { $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "account.xiaomi.com" }
                .map { ($0.name, $0.value) },
            uniquingKeysWith: { _, last in last }
        )
        guard let userId = values[userIdCookie], !userId.isEmpty,
              let passToken = values[passTokenCookie], !passToken.isEmpty
        else {
            return nil
        }
        return (userId, passToken)
    }
}

// The callback is followed explicitly, validating each hop. The signed data
// endpoint never follows a redirect carrying the health service cookie.
final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

enum ServiceCallbackError: Error {
    case destination, missingCookie, hopLimit
    case http(Int)
}

extension MiWebLogin {
    static func headerKey(_ response: HTTPURLResponse) -> Data? {
        guard let value = response.value(forHTTPHeaderField: "Extension-Pragma"),
              let fields = MiJSON.object(from: Data(value.utf8)), let encoded = fields["ssecurity"] as? String,
              let key = Data(base64Encoded: encoded), !key.isEmpty else { return nil }
        return key
    }

    /// Collect service cookies across the bounded Xiaomi callback chain in an isolated
    /// in-memory jar. The account login cookie never enters this transport.
    static func serviceCredentials(from callback: URL, key: Data?, protocols: [AnyClass]? = nil,
                                   onRequest: @Sendable () -> Void = {}) async throws -> (key: Data?, cookies: String) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        if let protocols { config.protocolClasses = protocols }
        let jar = config.httpCookieStorage
        let transport = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
        defer { transport.invalidateAndCancel() }
        var destination = callback
        var key = key
        for _ in 0..<6 {
            try Task.checkCancellation()
            guard ServiceURL.trusted(destination) else { throw ServiceCallbackError.destination }
            onRequest()
            let (_, response) = try await transport.data(for: URLRequest(url: destination))
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if ["account.xiaomi.com", "sts-hlth.io.mi.com"].contains(destination.host?.lowercased() ?? "") {
                key = headerKey(http) ?? key
            }
            if let fields = http.allHeaderFields as? [String: String] {
                let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: destination)
                jar?.setCookies(cookies, for: destination, mainDocumentURL: destination)
            }
            if (300...399).contains(http.statusCode) {
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: destination)?.absoluteURL
                else { throw ServiceCallbackError.destination }
                destination = next
                continue
            }
            guard (200..<300).contains(http.statusCode) else { throw ServiceCallbackError.http(http.statusCode) }
            let allowed: Set<String> = ["serviceToken", "miothealth_serviceToken", "yetAnotherServiceToken",
                                        "userId", "cUserId", "miothealth_slh", "miothealth_ph"]
            let accepted = (jar?.cookies ?? []).filter { allowed.contains($0.name) && !$0.value.isEmpty }
            guard accepted.contains(where: { $0.name == "serviceToken" || $0.name == "miothealth_serviceToken" }),
                  let header = HTTPCookie.requestHeaderFields(with: accepted)["Cookie"], !header.isEmpty
            else { throw ServiceCallbackError.missingCookie }
            return (key, header)
        }
        throw ServiceCallbackError.hopLimit
    }
}
