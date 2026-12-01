import Foundation

/// 一次成功登录后的会话凭据（对应 Python `_login_with_token` 得到的字段）。
struct MiSessionState: Sendable {
    /// 解 Base64 后的 ssecurity 原始字节，用于派生 RC4 密钥。
    let ssecurity: [UInt8]
    /// 重定向后收集到的会话 Cookie 串（`name=value; name=value`）。
    let cookies: String
}

enum MiLoginError: LocalizedError {
    case badPayload(String)
    case loginRejected(code: Int?, description: String?)
    case network(Error)

    var errorDescription: String? {
        switch self {
        case .badPayload(let detail):
            return "登录响应格式异常：\(detail)"
        case .loginRejected(let code, let description):
            return "登录被拒绝（code=\(code ?? -1)）：\(description ?? "未知错误")"
        case .network(let error):
            return "网络错误：\(error.localizedDescription)"
        }
    }
}

/// 登录 HTTP 客户端（对应 Python `_login_with_token` + `_read_login_payload`）。
enum MiSessionClient {
    private static let loginPrefix = "&&&START&&&"

    /// 用小米账号 Cookie 换取服务会话。
    /// - Parameters:
    ///   - userId: account.xiaomi.com Cookie 中的 userId
    ///   - passToken: 账号 Cookie 中的 passToken（有效期短，过期后需重新获取）
    static func login(userId: String, passToken: String, metrics: RequestMetrics? = nil, protocols: [AnyClass]? = nil) async throws -> MiSessionState {
        try Task.checkCancellation()
        var request = URLRequest(url: URL(string: "https://account.xiaomi.com/pass/serviceLogin?_json=true&sid=miothealth")!)
        request.setValue("userId=\(userId); passToken=\(passToken)", forHTTPHeaderField: "Cookie")

        request.timeoutInterval = 15
        metrics?.request()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        if let protocols { config.protocolClasses = protocols }
        let transport = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
        defer { transport.invalidateAndCancel() }
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw MiLoginError.network(URLError(.badServerResponse))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw MiAPIError.http(http.statusCode)
        }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix(loginPrefix) else {
            throw MiLoginError.badPayload("响应缺少 \(loginPrefix) 前缀")
        }

        let json = text.dropFirst(loginPrefix.count).data(using: .utf8) ?? Data()
        guard let obj = MiJSON.object(from: json) else {
            throw MiLoginError.badPayload("无法解析 JSON")
        }

        if let field = obj["code"] {
            guard let code = MiJSON.controlInteger(field) else { throw MiLoginError.badPayload("无效的状态码") }
            if code != 0 { throw MiAPIError.api(code: code, message: nil) }
        }
        // A successful grant can omit a renewed account token. Only the service
        // key and callback are required for signed health queries.
        guard let location = obj["location"] as? String, let callback = URL(string: location) else {
            throw MiLoginError.badPayload("缺少运动健康回调地址")
        }
        let key = (obj["ssecurity"] as? String).flatMap { Data(base64Encoded: $0) } ?? MiWebLogin.headerKey(http)
        do {
            let grant = try await MiWebLogin.serviceCredentials(from: callback, key: key, protocols: protocols) { metrics?.request() }
            guard let secret = grant.key, !secret.isEmpty else { throw MiLoginError.badPayload("运动健康回调未提供服务密钥") }
            return MiSessionState(ssecurity: Array(secret), cookies: grant.cookies)
        } catch ServiceCallbackError.http(let code) { throw MiAPIError.http(code) }
          catch ServiceCallbackError.missingCookie { throw MiLoginError.badPayload("缺少运动健康服务 Cookie") }
          catch ServiceCallbackError.destination { throw MiLoginError.badPayload("服务回调地址无效") }
          catch ServiceCallbackError.hopLimit { throw MiLoginError.badPayload("服务回调未完成") }
    }
}
