import AppKit
import WebKit

@MainActor
final class LoginWindow: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private let page: WKWebView
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let status = NSTextField(wrappingLabelWithString: "请在小米官方页面登录，完成后将自动连接运动健康服务。")
    private let button = NSButton(title: "我已登录，开始只读检查", target: nil, action: nil)
    private var continuation: CheckedContinuation<ReadOnlyCloud, Error>?
    private var cookieTimer: Timer?
    private var connectionTask: Task<Void, Never>?
    private var checking = false
    private var attemptedAutomatically = false
    private var region: MiRegion = .cn

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        page = WKWebView(frame: .zero, configuration: config)
        super.init()
        page.navigationDelegate = self
        page.uiDelegate = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "HealthMi · 小米官方登录"
        button.target = self
        button.action = #selector(check)
        let row = NSStackView(views: [status, button])
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 8
        let root = NSView()
        root.addSubview(page)
        root.addSubview(row)
        for view in [page as NSView, row as NSView] { view.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            row.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            status.widthAnchor.constraint(equalTo: row.widthAnchor),
            page.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            page.topAnchor.constraint(equalTo: root.topAnchor),
            page.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -8)
        ])
        window.contentView = root
    }

    func authorize(region: MiRegion) async throws -> ReadOnlyCloud {
        self.region = region
        return try await withCheckedThrowingContinuation { result in
            continuation = result
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.inspectLogin(automatic: true) }
            }
            cookieTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            page.load(URLRequest(url: MiWebLogin.loginURL))
        }
    }

    @objc private func check() {
        inspectLogin(automatic: false)
    }

    private func inspectLogin(automatic: Bool) {
        guard continuation != nil, !checking, !(automatic && attemptedAutomatically) else { return }
        checking = true
        page.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            Task { @MainActor [weak self] in
                guard let self, self.continuation != nil else { return }
                guard ReadOnlyCloud.loginCredentials(from: cookies) != nil else {
                    self.checking = false
                    if !automatic { self.report(LoginExchangeError.missingCookies.label) }
                    return
                }
                self.attemptedAutomatically = true
                self.button.isEnabled = false
                self.connectionTask = Task { await self.connect(cookies: cookies) }
            }
        }
    }

    private func connect(cookies: [HTTPCookie]) async {
        var phase = "运动健康登录验证"
        do {
            report("已检测到网页登录，正在验证运动健康服务…")
            let grant = try await ReadOnlyCloud.login(cookies: cookies)
            try Task.checkCancellation()
            phase = "运动健康服务连接"
            report("登录验证通过，正在建立运动健康服务会话…")
            let cloud = try await ReadOnlyCloud.connect(grant, region: region)
            if Task.isCancelled || continuation == nil {
                await cloud.close()
                return
            }
            report("运动健康服务连接成功，开始只读查询。")
            connectionTask = nil
            finish(.success(cloud))
        } catch {
            guard continuation != nil else { return }
            let reason: String
            if let loginError = error as? LoginExchangeError { reason = loginError.label }
            else if let apiError = error as? MiAPIError { reason = apiError.label }
            else if let networkError = error as? URLError { reason = "网络错误（\(networkError.code.rawValue)）" }
            else { reason = "请求未完成" }
            report("\(phase)失败，\(reason)")
            checking = false
            button.isEnabled = true
            connectionTask = nil
        }
    }

    private func report(_ message: String) {
        status.stringValue = message
        print("登录检查 · " + message)
        fflush(stdout)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard ServiceURL.loginNavigationAllowed(navigationAction.request.url) else {
            let destination = navigationAction.request.url?.host ?? navigationAction.request.url?.scheme ?? "未知"
            report("登录页面跳转被拦截，目标为 \(destination)。")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, ServiceURL.loginNavigationAllowed(navigationAction.request.url) {
            page.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let host = webView.url?.host { window.title = "小米登录 · " + host }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        inspectLogin(automatic: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        report("登录页面加载失败（错误码 \((error as NSError).code)），可在当前窗口重试检查。")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(MiAPIError.network))
    }

    func windowWillClose(_ notification: Notification) {
        finish(.failure(MiAPIError.cancelled))
    }

    private func finish(_ result: Result<ReadOnlyCloud, Error>) {
        guard let waiting = continuation else { return }
        continuation = nil
        cookieTimer?.invalidate()
        cookieTimer = nil
        connectionTask?.cancel()
        connectionTask = nil
        page.stopLoading()
        window.orderOut(nil)
        waiting.resume(with: result)
    }
}
