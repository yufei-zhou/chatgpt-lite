import AppKit
import WebKit
import UniformTypeIdentifiers

/// The conversation pane: a transparent WKWebView rendering Markdown, math and code. Talks to the page through `window.Ask`.
final class TranscriptView: NSView, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let webView: DragWebView
    private(set) var isReady = false
    private var pending: [String] = []
    /// Text scrolling under the window's top edge or the input box fades out instead of being cut off.
    private let fade = CAGradientLayer()
    static let fadeHeight: CGFloat = 16

    var onMessage: ((String, [String: Any]) -> Void)?
    private let files = AskSchemeHandler()
    /// Where the page's pictures (ask://image/…) are read from.
    var store: Store {
        get { files.store ?? .shared }
        set { files.store = newValue }
    }

    override init(frame: NSRect) {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(files, forURLScheme: "ask")
        cfg.suppressesIncrementalRendering = false
        cfg.preferences.isTextInteractionEnabled = true
        let ucc = WKUserContentController()
        cfg.userContentController = ucc
        webView = DragWebView(frame: .zero, configuration: cfg)
        super.init(frame: frame)

        ucc.add(WeakMessageHandler(self), name: "ask")
        // The page keeps its own things clear of the strip along the top; it has the height from here.
        ucc.addUserScript(WKUserScript(source: "window.AskStrip = \(Int(DragStrip.height));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        if Settings.debugHooks { webView.isInspectable = true }
        addSubview(webView)
        wantsLayer = true
        fade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        layer?.mask = fade
        webView.load(URLRequest(url: URL(string: "ask://app/index.html")!))
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Sized here rather than in layout(): a hidden view is not laid out, and the page should already have its
    /// size when the window opens up to show it.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        webView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        let edge = bounds.height > 0 ? min(0.5, Self.fadeHeight / bounds.height) : 0
        fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        CATransaction.commit()
    }

    // MARK: JS calls

    /// Calls `Ask.<fn>(args…)` with JSON-encoded arguments; queued until the page is ready.
    func call(_ fn: String, _ args: Any...) {
        let encoded = args.map { arg -> String in
            if arg is NSNull { return "null" }
            if let data = try? JSONSerialization.data(withJSONObject: arg, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
               let s = String(data: data, encoding: .utf8) { return s }
            return "null"
        }
        let js = "Ask.\(fn)(\(encoded.joined(separator: ",")))"
        if isReady { webView.evaluateJavaScript(js, completionHandler: nil) } else { pending.append(js) }
    }

    func evaluate(_ js: String, completion: @escaping (Any?) -> Void) {
        webView.evaluateJavaScript(js) { result, _ in completion(result) }
    }

    // MARK: Messages from the page

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "ready" {
            isReady = true
            let queued = pending
            pending = []
            for js in queued { webView.evaluateJavaScript(js, completionHandler: nil) }
        }
        onMessage?(type, body)
    }

    // MARK: Navigation: everything external opens in the default browser

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if url.scheme == "ask" { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false
        webView.load(URLRequest(url: URL(string: "ask://app/index.html")!))
    }
}

/// With ⌘ held, a press anywhere on the page moves the window, as a press on the strip along the top does.
final class DragWebView: WKWebView {
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let window {
            window.performDrag(with: event)
            return
        }
        super.mouseDown(with: event)
    }
}

/// An invisible strip along the card's top edge, where text scrolling out of view fades: a press there moves the
/// window, as a window's title bar does. Scrolling over it still scrolls what is under it. The page still follows the
/// pointer here, so it is the page that shows an arrow over this strip (app.js, `in-strip`).
final class DragStrip: NSView {
    weak var scrollTarget: NSView?
    static let height: CGFloat = 20  // the page has it as window.AskStrip (app.js STRIP)

    override var mouseDownCanMoveWindow: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func scrollWheel(with event: NSEvent) {
        if let scrollTarget { scrollTarget.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}

/// Breaks the retain cycle between WKUserContentController and its handler.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}

/// Serves ask://app/<file> from the bundle's web folder and ask://image/<id> from the image store.
final class AskSchemeHandler: NSObject, WKURLSchemeHandler {
    /// Unit tests point this at the page's files in the source folder (they run without the app's bundle).
    nonisolated(unsafe) static var testWebRoot: URL?
    private let webRoot = (AskSchemeHandler.testWebRoot
        ?? Bundle.main.resourceURL!.appendingPathComponent("web", isDirectory: true)).standardizedFileURL
    /// The store whose pictures are served (the shared one unless told otherwise).
    var store: Store?

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let host = url.host else {
            task.didFailWithError(URLError(.badURL)); return
        }
        var fileURL: URL?
        let path = url.path.removingPercentEncoding ?? url.path
        if host == "app" {
            let candidate = webRoot.appendingPathComponent(String(path.drop(while: { $0 == "/" }))).standardizedFileURL
            if candidate.path.hasPrefix(webRoot.path + "/") { fileURL = candidate }
        } else if host == "image" {
            let name = (path as NSString).lastPathComponent
            if !name.contains("/") && !name.hasPrefix(".") { fileURL = (store ?? .shared).imageURL(name) }
        }
        guard let fileURL, let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": mime,
            "Content-Length": String(data.count),
            "Cache-Control": "no-store",
        ])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
