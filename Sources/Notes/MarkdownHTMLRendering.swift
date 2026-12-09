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

@MainActor enum MarkdownHTMLWheelRouter {
    @MainActor fileprivate final class Viewport {
        let id: ObjectIdentifier
        weak var clip: NSClipView?
        var embeds = 1

        init(_ clip: NSClipView) {
            id = ObjectIdentifier(clip)
            self.clip = clip
        }

        func contains(_ location: NSPoint, in window: NSWindow) -> Bool {
            guard let clip, clip.window === window else { return false }
            let point = clip.convert(location, from: nil)
            guard clip.bounds.contains(point), clip.visibleRect.contains(point) else { return false }
            var ancestor: NSView? = clip
            while let view = ancestor {
                guard !view.isHidden, view.alphaValue > 0 else { return false }
                ancestor = view.superview
            }
            return true
        }
    }

    private static var hosts: [ObjectIdentifier: Viewport] = [:]
    private static var monitor: Any?

    fileprivate static func register(_ clip: NSClipView) -> Viewport {
        let id = ObjectIdentifier(clip)
        if let viewport = hosts[id], viewport.clip === clip {
            viewport.embeds += 1
            return viewport
        }
        let viewport = Viewport(clip)
        hosts[id] = viewport
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                let handled = MainActor.assumeIsolated {
                    if let window = event.window {
                        return forward(event, at: event.locationInWindow, in: window)
                    }
                    return false
                }
                return handled ? nil : event
            }
        }
        return viewport
    }

    fileprivate static func unregister(_ viewport: Viewport) {
        guard hosts[viewport.id] === viewport else { return }
        viewport.embeds -= 1
        if viewport.embeds == 0 { hosts.removeValue(forKey: viewport.id) }
        if hosts.isEmpty, let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
    }

    static func forward(_ event: NSEvent, at location: NSPoint, in window: NSWindow) -> Bool {
        guard event.type == .scrollWheel, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
              hosts.values.contains(where: { $0.contains(location, in: window) }),
              let hit = (window.contentView?.superview ?? window.contentView)?.hitTest(location) else { return false }
        var candidate: NSView? = hit
        while let view = candidate {
            if let embedded = view as? MarkdownHTMLView {
                return embedded.forwardScrollEvent(event, at: location, in: window, hitView: hit)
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
    private var paper = false
    private var embedded = true
    var hasPendingLoad: Bool { pendingSource != nil }
    private(set) var contentHeight: CGFloat = 24
    private(set) var hasMeasuredContent = false
    nonisolated(unsafe) private var scrollHost: MarkdownHTMLWheelRouter.Viewport?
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

    func configure(source: String, dark: Bool, accent: NSColor, defersInitialLoad: Bool = false,
                   paper: Bool = false, embedded: Bool = true) {
        self.paper = paper
        self.embedded = embedded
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
        webView.loadHTMLString(NotebookCustomUI.document(source: source, theme: coordinator.theme, embedded: embedded, paper: paper), baseURL: nil)
    }

    override func layout() {
        super.layout()
        activeWebView?.frame = bounds
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerScrollHost()
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        registerScrollHost()
    }
    private func registerScrollHost() {
        let clip = activeWebView != nil && window != nil ? enclosingScrollView?.contentView : nil
        if let clip, scrollHost?.clip === clip { return }
        unregisterScrollHost()
        if let clip { scrollHost = MarkdownHTMLWheelRouter.register(clip) }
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
        guard let scrollHost else { return }
        self.scrollHost = nil
        MarkdownHTMLWheelRouter.unregister(scrollHost)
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
        if let scrollHost { Task { @MainActor in MarkdownHTMLWheelRouter.unregister(scrollHost) } }
    }
    private final class WeakHeightHandler: NSObject, WKScriptMessageHandler {
        weak var owner: MarkdownHTMLView?
        init(_ owner: MarkdownHTMLView) { self.owner = owner }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            owner?.userContentController(userContentController, didReceive: message)
        }
    }
}
