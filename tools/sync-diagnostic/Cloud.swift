import Foundation

struct HealthGrant {
    let secret: Data
    let callback: URL
}

enum LoginExchangeError: Error {
    case missingCookies, malformedResponse, missingFields, timedOut

    var label: String {
        switch self {
        case .missingCookies: return "尚未检测到网页登录凭据，请在上方完成登录。"
        case .malformedResponse: return "运动健康登录接口返回了无法解析的内容，可点击按钮重试。"
        case .missingFields: return "运动健康登录接口缺少服务密钥或回调地址，可点击按钮重试。"
        case .timedOut: return "运动健康登录请求超时，当前窗口保留登录状态，可点击按钮重试。"
        }
    }
}

// The callback is followed explicitly, validating each hop. The signed data
// endpoint never follows a redirect carrying the health service cookie.
private final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

actor ReadOnlyCloud {
    private static let path = "/app/v1/data/get_fitness_data_by_time"
    private let target: URL
    private let region: MiRegion
    private let secret: [UInt8]
    private let cookies: String
    private let session: URLSession
    private(set) var requests = 0
    private(set) var pages = 0

    private static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 40
        return config
    }

    private init(secret: Data, region: MiRegion, cookies: String, protocols: [AnyClass]?) {
        self.region = region
        target = URL(string: region.baseURL + Self.path)!
        self.secret = Array(secret)
        self.cookies = cookies
        let config = Self.configuration()
        if let protocols { config.protocolClasses = protocols }
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        session = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
    }

    static func restore(_ saved: SavedServiceSession, region: MiRegion, protocols: [AnyClass]? = nil) throws -> ReadOnlyCloud {
        guard saved.region == region.rawValue, !saved.secret.isEmpty, !saved.cookies.isEmpty else {
            throw SessionCacheError.invalidSession
        }
        return ReadOnlyCloud(secret: saved.secret, region: region, cookies: saved.cookies, protocols: protocols)
    }

    func savedSession() -> SavedServiceSession {
        SavedServiceSession(region: region.rawValue, secret: Data(secret), cookies: cookies)
    }

    static func loginCredentials(from cookies: [HTTPCookie]) -> (userId: String, passToken: String)? {
        let accountCookies = cookies.filter {
            $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "account.xiaomi.com"
        }
        return MiWebLogin.credentials(from: accountCookies)
    }

    static func login(cookies: [HTTPCookie], protocols: [AnyClass]? = nil) async throws -> HealthGrant {
        guard let credentials = loginCredentials(from: cookies) else {
            throw LoginExchangeError.missingCookies
        }
        let config = configuration()
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        if let protocols { config.protocolClasses = protocols }
        let transport = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
        defer { transport.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://account.xiaomi.com/pass/serviceLogin?_json=true&sid=miothealth")!)
        request.timeoutInterval = 15
        request.setValue("userId=\(credentials.userId); passToken=\(credentials.passToken)", forHTTPHeaderField: "Cookie")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw LoginExchangeError.timedOut
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw MiAPIError.network }
        guard http.statusCode == 200 else { throw MiAPIError.http(http.statusCode) }
        let prefix = "&&&START&&&"
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.hasPrefix(prefix),
              let fields = MiJSON.object(from: Data(text.dropFirst(prefix.count).utf8))
        else { throw LoginExchangeError.malformedResponse }
        if let code = MiJSON.int(fields["code"]), code != 0 { throw MiAPIError.service(code) }
        guard let encoded = fields["ssecurity"] as? String,
              let secret = Data(base64Encoded: encoded), !secret.isEmpty,
              let location = fields["location"] as? String, let callback = URL(string: location)
        else { throw LoginExchangeError.missingFields }
        guard ServiceURL.trusted(callback) else { throw MiAPIError.untrustedDestination }
        return HealthGrant(secret: secret, callback: callback)
    }

    static func connect(_ grant: HealthGrant, region: MiRegion, protocols: [AnyClass]? = nil) async throws -> ReadOnlyCloud {
        let config = configuration()
        if let protocols { config.protocolClasses = protocols }
        let jar = config.httpCookieStorage
        let transport = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
        defer { transport.invalidateAndCancel() }
        var dest = grant.callback
        for _ in 0..<6 {
            try Task.checkCancellation()
            guard ServiceURL.trusted(dest) else { throw MiAPIError.untrustedDestination }
            let (_, response) = try await transport.data(for: URLRequest(url: dest))
            guard let http = response as? HTTPURLResponse else { throw MiAPIError.network }
            if let fields = http.allHeaderFields as? [String: String] {
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: dest) {
                    jar?.setCookies([cookie], for: dest, mainDocumentURL: dest)
                }
            }
            if (300...399).contains(http.statusCode) {
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: dest)?.absoluteURL,
                      ServiceURL.trusted(next) else { throw MiAPIError.untrustedDestination }
                dest = next
                continue
            }
            guard (200..<300).contains(http.statusCode) else { throw MiAPIError.http(http.statusCode) }
            // Data requests use only service callback cookies from this in-memory jar.
            let allowed = Set(["serviceToken", "miothealth_serviceToken", "yetAnotherServiceToken",
                               "userId", "cUserId", "miothealth_slh", "miothealth_ph"])
            let accepted = (jar?.cookies ?? []).filter { allowed.contains($0.name) && !$0.value.isEmpty }
            let names = Set(accepted.map(\.name))
            guard names.contains("serviceToken") || names.contains("miothealth_serviceToken") else { throw MiAPIError.auth }
            let header = HTTPCookie.requestHeaderFields(with: accepted)["Cookie"] ?? ""
            guard !header.isEmpty else { throw MiAPIError.auth }
            return ReadOnlyCloud(secret: grant.secret, region: region, cookies: header, protocols: protocols)
        }
        throw MiAPIError.invalidResponse("callback")
    }

    func fetch(_ key: QueryKey, day: DayWindow) async throws -> [MiItem] {
        let bounds = day.bounds(for: key)
        return try await fetchWindow(key, first: bounds.lowerBound, after: bounds.upperBound, calendar: day.calendar)
    }

    private func fetchWindow(_ key: QueryKey, first: Date, after: Date, calendar: Calendar) async throws -> [MiItem] {
        let days = calendar.dateComponents([.day], from: first, to: after).day ?? 1
        do {
            return try await MiPagination.fetch { cursor in
                try await self.page(key, from: Int(first.timeIntervalSince1970),
                                    through: Int(after.timeIntervalSince1970) - 1, cursor: cursor)
            }
        } catch MiAPIError.paginationLimit where days > 1 {
            guard let middle = calendar.date(byAdding: .day, value: days / 2, to: first) else {
                throw MiAPIError.invalidDate
            }
            let earlier = try await fetchWindow(key, first: first, after: middle, calendar: calendar)
            let later = try await fetchWindow(key, first: middle, after: after, calendar: calendar)
            return earlier + later
        }
    }

    private func page(_ key: QueryKey, from start: Int, through end: Int, cursor: String?) async throws -> MiPage {
        let payload = Wire.dataString(startTime: start, endTime: end, key: key.rawValue, nextKey: cursor)
        if let cursor, MiJSON.object(from: Data(payload.utf8))?["next_key"] as? String != cursor {
            throw MiAPIError.invalidResponse("cursor-encoding")
        }
        let nonce = MiCrypto.genNonce()
        let signed = MiCrypto.genSignedNonce(ssecurity: secret, nonce: nonce)
        var form = ["data": payload]
        form["rc4_hash__"] = MiCrypto.genSignature(method: "POST", path: Self.path, values: form, signedNonce: signed)
        var fields = form.mapValues { Data(MiCrypto.rc4Crypt(key: signed, payload: Array($0.utf8))).base64EncodedString() }
        fields["signature"] = MiCrypto.genSignature(method: "POST", path: Self.path, values: fields, signedNonce: signed)
        fields["_nonce"] = Data(nonce).base64EncodedString()
        let encoded = fields.map { key, value in key + "=" + value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue(cookies, forHTTPHeaderField: "Cookie")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(encoded.joined(separator: "&").utf8)
        try Task.checkCancellation()
        requests += 1
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MiAPIError.network }
        guard http.statusCode == 200 else { throw MiAPIError.http(http.statusCode) }
        guard let encrypted = Data(base64Encoded: body),
              let obj = MiJSON.object(from: Data(MiCrypto.rc4Crypt(key: signed, payload: Array(encrypted))))
        else { throw MiAPIError.invalidResponse("body") }
        let result = try PageDecoder.decode(obj)
        pages += 1
        return result
    }

    func close() { session.invalidateAndCancel() }
}
