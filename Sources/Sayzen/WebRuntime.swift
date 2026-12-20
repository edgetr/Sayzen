import AppKit
import WebKit

/// Serves only Sayzen's bundled pages (web/ built into Resources/Web/app). It never opens arbitrary local paths.
final class BundledWebScheme: NSObject, WKURLSchemeHandler {
    let root: URL
    let assets: LocalAssetRegistry
    init(root: URL, assets: LocalAssetRegistry) { self.root = root.standardizedFileURL.resolvingSymlinksInPath(); self.assets = assets }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        if url.path == "/__local_asset__" {
            do {
                let asset = try assets.response(for: url)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: asset.headers)!
                urlSchemeTask.didReceive(response); urlSchemeTask.didReceive(asset.data); urlSchemeTask.didFinish()
            } catch { urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile)) }
            return
        }
        guard let (response, data) = bundledResponse(for: url) else { urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return }
        urlSchemeTask.didReceive(response); urlSchemeTask.didReceive(data); urlSchemeTask.didFinish()
    }
    /// A bundled file under `root` and its headers, or nil when the path leaves `root` or names nothing.
    /// Never `/__local_asset__`: those are answered by `assets` above and are never cached.
    func bundledResponse(for url: URL) -> (HTTPURLResponse, Data)? {
        let path = url.path.isEmpty || url.path == "/" ? "index.html" : String(url.path.dropFirst())
        let key = root.path + "/" + path
        let file: (data: Data, mime: String, immutable: Bool)
        if let cached = Self.cache.file(key) {
            file = (cached.data, cached.mime, true)
        } else {
            let resolved = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: resolved) else { return nil }
            let relative = String(resolved.path.dropFirst(root.path.count + 1))
            // Vite names everything in app/assets by its content hash, so a name always means the same bytes: those are
            // read from disk once and shared by every page. Only a path that is already its own resolved form is kept,
            // so every cached key passed the check above. The pages and the files beside them are read each time.
            let immutable = relative == path && relative.hasPrefix(Self.hashedAssets)
            file = (data, Self.mime(resolved.pathExtension), immutable)
            if immutable { Self.cache.store(key, data: data, mime: file.mime) }
        }
        var headers = [
            "Content-Type": file.mime, "Content-Length": String(file.data.count), "Access-Control-Allow-Origin": "*",
            "Cache-Control": file.immutable ? "public, max-age=31536000, immutable" : "no-store", "X-Content-Type-Options": "nosniff"
        ]
        // Every page loads only bundled files: nothing an answer or a page renders can reach the network.
        if file.mime == "text/html" { headers["Content-Security-Policy"] = Self.contentSecurityPolicy }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else { return nil }
        return (response, file.data)
    }
    static let hashedAssets = "app/assets/"
    static func mime(_ pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "js", "mjs": return "application/javascript"
        case "css": return "text/css"
        case "html": return "text/html"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "woff2": return "font/woff2"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }
    /// One for the whole app: the main window, pill, island and notifications load the same scripts, styles and fonts.
    static let cache = BundledFileCache()
    /// The pages carry no inline script (web/vite.config.ts writes the same policy into each page).
    static let contentSecurityPolicy =
        "default-src 'self' data: blob:; script-src 'self'; style-src 'self' 'unsafe-inline'; " +
        "img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; media-src 'self' data: blob:; " +
        "object-src 'none'; frame-src 'none'; base-uri 'self'; form-action 'none'"
    /// Pages load from sayzen://localhost/<page>.
    static let scheme = "sayzen"
    static let host = "localhost"
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) { }
}

/// The hashed files every page shares, kept in memory after the first read. Scheme tasks arrive on the main thread,
/// but the lock keeps it safe from anywhere.
final class BundledFileCache: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (data: Data, mime: String)] = [:]
    func file(_ key: String) -> (data: Data, mime: String)? { lock.withLock { files[key] } }
    func store(_ key: String, data: Data, mime: String) { lock.withLock { files[key] = (data, mime) } }
    var count: Int { lock.withLock { files.count } }
}

private final class InteractiveWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor final class WebSurface: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let label: String
    let view: WKWebView
    weak var coordinator: WebCoordinator?
    var isLoaded = false
    var isReady = false
    private let request: URLRequest
    private var loadStarted = false
    /// `loadNow: false` creates the view without starting its page; `load()` starts it later.
    init(label: String, page: String, root: URL, assets: LocalAssetRegistry, loadNow: Bool = true) {
        self.label = label
        request = URLRequest(url: URL(string: "\(BundledWebScheme.scheme)://\(BundledWebScheme.host)/\(page)")!)
        let configuration = WKWebViewConfiguration()
        // Hidden windows (the pill, the island, a closed main window) must appear instantly when needed,
        // so WebKit may not throttle or suspend them in the background.
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.setURLSchemeHandler(BundledWebScheme(root: root, assets: assets), forURLScheme: BundledWebScheme.scheme)
        let controller = WKUserContentController()
        // Every page reaches the engine through Sayzen's bridge (web/public/sayzen-bridge.js), injected before the page runs.
        if let source = try? String(contentsOf: root.appendingPathComponent("app/sayzen-bridge.js"), encoding: .utf8) {
            let prefix = "window.__SAYZEN_SURFACE__=\(Self.json(label));\n"
            controller.addUserScript(WKUserScript(source: prefix + source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        configuration.userContentController = controller
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        view = InteractiveWebView(frame: .zero, configuration: configuration)
        super.init()
        controller.add(self, name: "sayzen")
        view.navigationDelegate = self; view.uiDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        view.isInspectable = false
        view.autoresizingMask = [.width, .height]
        if loadNow { load() }
    }
    /// Starts loading the page once; later calls do nothing.
    func load() {
        guard !loadStarted else { return }
        loadStarted = true
        view.load(request)
    }
    static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject([value]), let data = try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed, .sortedKeys]), let text = String(data: data, encoding: .utf8) else { return "null" }
        return String(text.dropFirst().dropLast())
    }
    func evaluate(_ source: String) { view.evaluateJavaScript(source, completionHandler: { _, _ in }) }
    func emit(_ event: String, _ payload: Any = NSNull()) {
        evaluate("window.__sayzenEmit?.(\(Self.json(event)),\(Self.json(payload)))")
        if label == "main" { DevBridgeServer.shared?.broadcast(event, payload) }
    }
    func snapshot(_ snapshot: [String: Any]) { self.snapshot(json: Self.json(snapshot)) }
    /// A snapshot already serialised: the pill and the island are sent the same one, so it is serialised once.
    func snapshot(json: String) {
        evaluate("window.SayzenOverlayAdapter?.apply(\(json))")
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == BundledWebScheme.scheme, message.frameInfo.securityOrigin.host == BundledWebScheme.host,
              let body = message.body as? [String: Any], let id = body["id"] as? Int, let command = body["command"] as? String else { return }
        let args = body["args"] as? [String: Any] ?? [:]
        Task { @MainActor [weak self] in
            guard let self, let coordinator = self.coordinator else { return }
            do {
                let result = try await coordinator.invoke(command, args: args, surface: self)
                self.evaluate("window.__sayzenResolve?.(\(id),\(Self.json(result ?? NSNull())))")
            } catch {
                self.evaluate("window.__sayzenReject?.(\(id),\(Self.json(LocalCommandError.payload(error))))")
            }
        }
    }
    // A disappearing island also removes the Stop button and the approval card.
    // Invalidate a pending operation before attempting to show the page again.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if isReady, label == "command-modal" {
            isReady = false
            coordinator?.computer.cancel()
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard label == "command-modal", isReady else { return }
        isReady = false
        isLoaded = false
        coordinator?.computer.cancel()
        view.load(request)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        coordinator?.surfaceLoaded(self)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.scheme == BundledWebScheme.scheme, url.host == BundledWebScheme.host { decisionHandler(.allow); return }
        if navigationAction.targetFrame?.isMainFrame != true, url.absoluteString == "about:blank" { decisionHandler(.allow); return }
        if navigationAction.navigationType == .linkActivated, ["https", "http", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, navigationAction.navigationType == .linkActivated, ["https", "http"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }
}
