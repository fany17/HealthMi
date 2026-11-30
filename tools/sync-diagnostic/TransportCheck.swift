import Foundation
import JavaScriptCore
import WebKit

// Only used by --self-test. Every request in BOTH sessions is intercepted.
private final class FixtureProtocol: URLProtocol {
    static let secret = Data([1, 2, 3, 4])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            let url = request.url!
            if url.host == "account.xiaomi.com", url.path == "/fixture-only" {
                reply(200, ["Set-Cookie": "serviceToken=fixture-service; Path=/; Secure"], Data())
                return
            }
            if url.host == "account.xiaomi.com", url.path == "/fixture-redirect" {
                reply(302, ["Location": "https://outside.invalid/blocked"], Data())
                return
            }
            guard url.host == "hlth.io.mi.com", url.path == "/app/v1/data/get_fitness_data_by_time",
                  request.httpMethod == "POST", request.value(forHTTPHeaderField: "Cookie") == "serviceToken=fixture-service"
            else { throw CheckError(description: "取数请求目标或 Cookie 不匹配") }
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = stream.read(&chunk, maxLength: chunk.count)
                    if n == 0 { break }
                    guard n > 0 else { throw CheckError(description: "读取测试请求失败") }
                    data.append(contentsOf: chunk.prefix(n))
                }
            }
            var form = URLComponents()
            form.percentEncodedQuery = String(decoding: data, as: UTF8.self)
            let fields = Dictionary(uniqueKeysWithValues: (form.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            guard let nonce = Data(base64Encoded: fields["_nonce"] ?? ""), nonce.count == 12,
                  let cipher = Data(base64Encoded: fields["data"] ?? "") else { throw MiAPIError.invalidResponse("test") }
            let key = MiCrypto.genSignedNonce(ssecurity: Array(Self.secret), nonce: Array(nonce))
            guard fields["signature"] == MiCrypto.genSignature(method: "POST", path: url.path, values: fields, signedNonce: key),
                  let query = MiJSON.object(from: Data(MiCrypto.rc4Crypt(key: key, payload: Array(cipher)))),
                  let kind = query["key"] as? String, QueryKey(rawValue: kind) != nil else { throw MiAPIError.invalidResponse("test") }
            var result: [String: Any] = ["data_list": [], "has_more": false]
            if kind == "sleep" && query["next_key"] == nil { result["has_more"] = true; result["next_key"] = "fixture-next" }
            let plain = try JSONSerialization.data(withJSONObject: ["code": 0, "result": result])
            reply(200, [:], Data(MiCrypto.rc4Crypt(key: key, payload: Array(plain))).base64EncodedData())
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    private func reply(_ code: Int, _ headers: [String: String], _ body: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
func checkTransport() async throws {
    let renderer = BootstrapRender()
    try await renderer.check()
    withExtendedLifetime(renderer) {}
    let js = JSContext()!
    js.evaluateScript("""
        var location = {origin:'https://account.xiaomi.com', pathname:'/pass/serviceLogin'};
        var document = {body: {innerText: '&&&START&&&' + JSON.stringify({ssecurity:'AQIDBA==',location:'https://account.xiaomi.com/fixture-only',passToken:'fixture-DO-NOT-EXPORT'})}};
        """)
    let fields = js.evaluateScript(LoginWindow.grantScript)?.toArray() as? [String]
    try verify(fields == ["AQIDBA==", "https://account.xiaomi.com/fixture-only"], "登录交换仅采用运动健康会话所需的两个字段")
    js.evaluateScript("location.origin = 'https://outside.invalid'")
    try verify(js.evaluateScript(LoginWindow.grantScript)?.isNull == true, "其他页面不解析登录响应")
    let day = try DayWindow(date: "2025-11-02", region: .cn, now: Date(timeIntervalSince1970: 1_800_000_000))
    let grant = HealthGrant(secret: FixtureProtocol.secret, callback: URL(string: "https://account.xiaomi.com/fixture-only")!)
    let cloud = try await ReadOnlyCloud.connect(grant, region: .cn, protocols: [FixtureProtocol.self])
    for kind in QueryKey.allCases {
        try verify(try await cloud.fetch(kind, day: day).isEmpty, "加密查询和完整返回 · " + kind.label)
    }
    let counts = await (cloud.requests, cloud.pages)
    try verify(counts == (4, 4), "两页睡眠和各一页心率，无自动重复请求")
    await cloud.close()
    let bad = HealthGrant(secret: FixtureProtocol.secret, callback: URL(string: "https://account.xiaomi.com/fixture-redirect")!)
    do {
        _ = try await ReadOnlyCloud.connect(bad, region: .cn, protocols: [FixtureProtocol.self])
        throw CheckError(description: "未拒绝跨域跳转")
    } catch MiAPIError.untrustedDestination { try verify(true, "服务回调拒绝跳转到外部网站") }
}

// Exercise WebKit's rendering of Xiaomi's anti-XSSI-prefixed JSON MIME type,
// using only a custom-scheme fixture, with no connection to a real account.
@MainActor
private final class BootstrapRender: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    private var browser: WKWebView?
    private var waiting: CheckedContinuation<Void, Error>?

    func check() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(self, forURLScheme: "healthmi-fixture")
        let view = WKWebView(frame: .zero, configuration: config)
        browser = view
        view.navigationDelegate = self
        try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            view.load(URLRequest(url: URL(string: "healthmi-fixture://local/bootstrap")!))
            DispatchQueue.main.asyncAfter(deadline: .now() + 35) { [weak self] in self?.finish(false) }
        }
        try verify(true, "macOS 临时 WebKit 窗口能读取带前缀的运动健康服务响应")
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let body = Data("&&&START&&&{\"code\":0}".utf8)
        let response = URLResponse(url: task.request.url!, mimeType: "application/json", expectedContentLength: body.count, textEncodingName: "utf-8")
        task.didReceive(response); task.didReceive(body); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript("document.body.innerText.trim().startsWith('&&&START&&&')") { value, _ in
            self.finish(value as? Bool == true)
        }
    }
    private func finish(_ ok: Bool) {
        guard let result = waiting else { return }
        waiting = nil
        browser?.stopLoading()
        browser = nil
        if ok { result.resume() } else { result.resume(throwing: CheckError(description: "WebKit 未显示模拟服务 JSON")) }
    }
}
