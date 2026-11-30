import AppKit
import WebKit

@MainActor
final class LoginWindow: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private static let page = URL(string: "https://account.xiaomi.com/pass/serviceLogin?sid=miothealth")!
    private static let exchange = URL(string: "https://account.xiaomi.com/pass/serviceLogin?_json=true&sid=miothealth")!
    private let page: WKWebView
    private let exchange: WKWebView
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let status = NSTextField(labelWithString: "请在小米官方页面登录，可在此关闭窗口取消。")
    private let button = NSButton(title: "我已登录，开始只读检查", target: nil, action: nil)
    private var continuation: CheckedContinuation<HealthGrant, Error>?
    private var checking = false

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        page = WKWebView(frame: .zero, configuration: config)
        exchange = WKWebView(frame: .zero, configuration: config)
        super.init()
        page.navigationDelegate = self
        page.uiDelegate = self
        exchange.navigationDelegate = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "HealthMi · 小米官方登录"
        button.target = self
        button.action = #selector(check)
        let row = NSStackView(views: [status, button])
        row.orientation = .horizontal
        row.distribution = .gravityAreas
        let root = NSView()
        root.addSubview(page)
        root.addSubview(row)
        for v in [page as NSView, row as NSView] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            row.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
            page.leadingAnchor.constraint(equalTo: root.leadingAnchor), page.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            page.topAnchor.constraint(equalTo: root.topAnchor), page.bottomAnchor.constraint(equalTo: row.topAnchor, constant: -8)
        ])
        window.contentView = root
    }

    func authorize() async throws -> HealthGrant {
        try await withCheckedThrowingContinuation { result in
            continuation = result
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            page.load(URLRequest(url: Self.page))
        }
    }

    @objc private func check() {
        guard continuation != nil, !checking else { return }
        checking = true
        button.isEnabled = false
        status.stringValue = "正在申请本次运动健康服务会话…"
        exchange.load(URLRequest(url: Self.exchange, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let request = navigationAction.request
        guard ServiceURL.trusted(request.url) else { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if webView === page, navigationAction.targetFrame == nil, ServiceURL.trusted(navigationAction.request.url) {
            page.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === page, let host = webView.url?.host { window.title = "小米登录 · " + host }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === page {
            if let url = page.url, ServiceURL.trusted(url), url.host?.hasSuffix(".mi.com") == true { check() }
            return
        }
        guard checking, let url = webView.url, ServiceURL.trusted(url),
              url.host == "account.xiaomi.com", url.path == Self.exchange.path,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              query.contains(where: { $0.name == "sid" && $0.value == "miothealth" }),
              query.contains(where: { $0.name == "_json" && $0.value == "true" })
        else { retry(); return }
        // Read ONLY the service bootstrap JSON in a separate same-store view.
        // Never run JavaScript on the interactive page or return passToken/userId.
        exchange.evaluateJavaScript(Self.grantScript) { [weak self] result, _ in
            guard let self, self.continuation != nil else { return }
            guard let fields = result as? [String], fields.count == 2,
                  let secret = Data(base64Encoded: fields[0]), !secret.isEmpty,
                  let url = URL(string: fields[1]) else { self.retry(); return }
            guard ServiceURL.trusted(url) else { self.finish(.failure(MiAPIError.untrustedDestination)); return }
            self.finish(.success(HealthGrant(secret: secret, callback: url)))
        }
    }

    static let grantScript = """
        (() => {
          if (location.origin !== 'https://account.xiaomi.com' || location.pathname !== '/pass/serviceLogin') return null;
          const text = document.body.innerText.trim();
          const prefix = '&&&START&&&';
          if (!text.startsWith(prefix)) return null;
          const data = JSON.parse(text.slice(prefix.length));
          if ((data.code && Number(data.code) !== 0) || typeof data.ssecurity !== 'string' || typeof data.location !== 'string') return null;
          return [data.ssecurity, data.location];
        })()
        """

    private func retry() {
        guard continuation != nil else { return }
        checking = false
        button.isEnabled = true
        status.stringValue = "尚未获得服务会话。请完成登录或验证后，再点右侧按钮。"
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        if webView === exchange { retry() }
        else { status.stringValue = "小米页面加载失败。请检查网络后关闭并重试。" }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(MiAPIError.network)) }
    func windowWillClose(_ notification: Notification) { finish(.failure(MiAPIError.cancelled)) }

    private func finish(_ result: Result<HealthGrant, Error>) {
        guard let waiting = continuation else { return }
        continuation = nil
        page.stopLoading()
        exchange.stopLoading()
        window.orderOut(nil)
        waiting.resume(with: result)
    }
}
