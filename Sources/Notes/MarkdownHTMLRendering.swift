import AppKit
import SwiftUI
import WebKit
import LectureCore

struct RenderedMarkdownHTML {
    let block: MarkdownHTMLBlock
    let view: MarkdownHTMLView
    let size: NSSize
    var foldedRange: NSRange { NSRange(location: block.range.location + 1, length: block.range.length - 1) }
}

@MainActor private enum MarkdownHTMLWheelRouter {
    private static var hosts: [ObjectIdentifier: Int] = [:]
    private static var monitor: Any?

    static func register(_ window: ObjectIdentifier) {
        hosts[window, default: 0] += 1
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let handled = MainActor.assumeIsolated { forward(event) }
            return handled ? nil : event
        }
    }

    static func unregister(_ window: ObjectIdentifier) {
        if let count = hosts[window], count > 1 { hosts[window] = count - 1 }
        else { hosts.removeValue(forKey: window) }
        if hosts.isEmpty, let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }

    private static func forward(_ event: NSEvent) -> Bool {
        guard let window = event.window, hosts[ObjectIdentifier(window)] != nil, window.attachedSheet == nil,
              let hit = (window.contentView?.superview ?? window.contentView)?.hitTest(event.locationInWindow) else { return false }
        var candidate: NSView? = hit
        while let view = candidate {
            if let embedded = view as? MarkdownHTMLView {
                return embedded.forwardScrollEvent(event, at: event.locationInWindow, in: window, hitView: hit)
            }
            candidate = view.superview
        }
        return false
    }
}

/// Only a bounded height crosses the frame boundary. HTML has the same opaque
/// origin, nonpersistent storage and navigation policy as standalone views.
@MainActor final class MarkdownHTMLView: NSView, WKScriptMessageHandler {
    private var activeWebView: WKWebView?
    var webView: WKWebView {
        if let activeWebView { return activeWebView }
        let view = makeWebView()
        activeWebView = view
        addSubview(view)
        registerScrollHost()
        return view
    }
    private let coordinator = NotebookHTMLSurface.Coordinator()
    private var loadedSource: String?
    private var pendingSource: String?
    var hasPendingLoad: Bool { pendingSource != nil }
    private(set) var contentHeight: CGFloat = 24
    private(set) var hasMeasuredContent = false
    nonisolated(unsafe) private var scrollWindow: ObjectIdentifier?
    var heightChanged: (() -> Void)?
    var waitsForHostLayout = false
    override var isFlipped: Bool { true }
    init() {
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityIdentifier("document.embeddedHTML")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(WeakHeightHandler(self), name: "notebookHTMLHeight")
        configuration.userContentController.addUserScript(.init(source: """
        window.addEventListener('message', event => {
          if (event.source === document.querySelector('iframe')?.contentWindow && event.data?.type === 'palladium-size') {
            window.webkit.messageHandlers.notebookHTMLHeight.postMessage(event.data.height);
          }
        });
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: bounds, configuration: configuration)
        view.navigationDelegate = coordinator
        view.setValue(false, forKey: "drawsBackground")
        return view
    }

    func configure(source: String, dark: Bool, accent: NSColor, defersInitialLoad: Bool = false) {
        coordinator.theme = NotebookHTMLSurface.theme(dark: dark, accent: Color(nsColor: accent), bottomInset: 0)
        if loadedSource == source, let activeWebView {
            coordinator.updateTheme(activeWebView)
            return
        }
        pendingSource = source
        if !defersInitialLoad || activeWebView != nil { startPendingLoad() }
    }

    func startPendingLoad() {
        guard let source = pendingSource else { return }
        pendingSource = nil
        loadedSource = source
        hasMeasuredContent = false
        isHidden = true
        webView.loadHTMLString(NotebookCustomUI.document(source: source, theme: coordinator.theme, embedded: true), baseURL: nil)
    }

    override func layout() {
        super.layout()
        activeWebView?.frame = bounds
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        unregisterScrollHost()
        registerScrollHost()
    }
    private func registerScrollHost() {
        guard scrollWindow == nil, activeWebView != nil, let window else { return }
        let id = ObjectIdentifier(window)
        scrollWindow = id
        MarkdownHTMLWheelRouter.register(id)
    }
    @discardableResult func forwardScrollEvent(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        return forwardScrollEvent(event, at: event.locationInWindow, in: window)
    }
    @discardableResult func forwardScrollEvent(_ event: NSEvent, at location: NSPoint, in targetWindow: NSWindow, hitView: NSView? = nil) -> Bool {
        guard event.type == .scrollWheel, let window, let webView = activeWebView, targetWindow === window, window.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, let scroll = enclosingScrollView,
              visibleRect.intersection(bounds).contains(convert(location, from: nil)),
              let hit = hitView ?? (window.contentView?.superview ?? window.contentView)?.hitTest(location),
              hit === webView || hit.isDescendant(of: webView) else { return false }
        scroll.scrollWheel(with: event)
        return true
    }
    private func unregisterScrollHost() {
        guard let scrollWindow else { return }
        self.scrollWindow = nil
        MarkdownHTMLWheelRouter.unregister(scrollWindow)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let number = message.body as? NSNumber else { return }
        let value = number.doubleValue
        guard value.isFinite, value >= 0 else { return }
        let height = min(10_000, max(24, ceil(value) + 2))
        guard !hasMeasuredContent || abs(height - contentHeight) > 1 else { return }
        contentHeight = height
        hasMeasuredContent = true
        heightChanged?()
        // Apply the measured height to TextKit before exposing the web content.
        // In particular, the first report must run even when the height is unchanged.
        if !waitsForHostLayout { revealMeasuredContent() }
    }
    func revealMeasuredContent() {
        if hasMeasuredContent { isHidden = false }
    }
    func stop() {
        unregisterScrollHost()
        pendingSource = nil
        heightChanged = nil
        activeWebView?.stopLoading()
        activeWebView?.configuration.userContentController.removeScriptMessageHandler(forName: "notebookHTMLHeight")
    }
    deinit {
        if let scrollWindow { Task { @MainActor in MarkdownHTMLWheelRouter.unregister(scrollWindow) } }
    }
    private final class WeakHeightHandler: NSObject, WKScriptMessageHandler {
        weak var owner: MarkdownHTMLView?
        init(_ owner: MarkdownHTMLView) { self.owner = owner }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            owner?.userContentController(userContentController, didReceive: message)
        }
    }
}
