import SwiftUI
import AppKit

/// Presents SwiftUI content in a transparent borderless panel anchored to the
/// control that opened it, so cards float directly over the window with no
/// native popover material or frame behind them.
struct TransparentPopoverPresenter<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let content: Content

    init(isPresented: Binding<Bool>, @ViewBuilder content: () -> Content) {
        _isPresented = isPresented
        self.content = content()
    }

    func makeCoordinator() -> PopoverCoordinator { PopoverCoordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        context.coordinator.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(anchor: nsView, content: AnyView(content), isPresented: $isPresented)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: PopoverCoordinator) {
        coordinator.tearDown()
    }
}

private struct PopoverSizedContent: View {
    let content: AnyView
    let onSize: (CGSize) -> Void

    var body: some View {
        content
            .fixedSize()
            .padding(28)
            .background(GeometryReader { geometry in
                Color.clear
                    .onAppear { onSize(geometry.size) }
                    .onChange(of: geometry.size) { _, size in onSize(size) }
            })
    }
}

final class TransparentPopoverPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor
final class PopoverCoordinator: NSObject {
    weak var anchorView: NSView?
    private var binding: Binding<Bool> = .constant(false)
    private var panel: TransparentPopoverPanel?
    private var hostingView: NSHostingView<PopoverSizedContent>?
    private var contentSize: CGSize = .zero
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var anchorWindowObservers: [NSObjectProtocol] = []

    func update(anchor: NSView, content: AnyView, isPresented: Binding<Bool>) {
        anchorView = anchor
        binding = isPresented
        if isPresented.wrappedValue {
            if let hostingView {
                hostingView.rootView = PopoverSizedContent(content: content) { [weak self] size in
                    self?.contentSizeChanged(size)
                }
            } else if panel == nil {
                show(content: content)
            }
        } else if panel != nil {
            hide(notify: false)
        }
    }

    func tearDown() {
        hide(notify: false, restoreFocus: false)
        NotificationCenter.default.removeObserver(self)
    }

    private func show(content: AnyView) {
        guard let anchor = anchorView, let anchorWindow = anchor.window else { return }
        let panel = TransparentPopoverPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.appearance = anchorWindow.effectiveAppearance
        panel.onCancel = { [weak self] in self?.dismiss() }

        let sized = PopoverSizedContent(content: content) { [weak self] size in self?.contentSizeChanged(size) }
        let hosting = NSHostingView(rootView: sized)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.autoresizingMask = [.width, .height]
        panel.alphaValue = 0
        panel.setFrame(NSRect(origin: anchorScreenRect(anchor).origin, size: CGSize(width: 1, height: 1)), display: false)

        self.panel = panel
        self.hostingView = hosting
        contentSize = .zero
        panel.contentView = hosting

        panel.orderFront(nil)
        panel.makeKey()
        installMonitors()

        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.hide(notify: true, restoreFocus: false) }
        }
        let center = NotificationCenter.default
        anchorWindowObservers.append(center.addObserver(forName: NSWindow.didMoveNotification, object: anchorWindow, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reposition() }
        })
        anchorWindowObservers.append(center.addObserver(forName: NSWindow.didResizeNotification, object: anchorWindow, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reposition() }
        })
    }

    private func hide(notify: Bool, restoreFocus: Bool = true) {
        let wasKey = panel?.isKeyWindow == true
        let anchorWindow = anchorView?.window
        removeMonitors()
        anchorWindowObservers.forEach { NotificationCenter.default.removeObserver($0) }
        anchorWindowObservers = []
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        panel?.orderOut(nil)
        panel = nil
        hostingView = nil
        contentSize = .zero
        if restoreFocus, wasKey, NSApp.isActive, let anchorWindow, anchorWindow.isVisible {
            anchorWindow.makeKey()
        }
        if notify {
            binding.wrappedValue = false
        }
    }

    private func dismiss() {
        guard panel != nil else { return }
        hide(notify: true)
    }

    private func contentSizeChanged(_ size: CGSize) {
        guard let panel, size.width > 1, size.height > 1 else { return }
        if abs(size.width - contentSize.width) > 0.5 || abs(size.height - contentSize.height) > 0.5 {
            contentSize = size
            hostingView?.frame = NSRect(origin: .zero, size: size)
            reposition()
        }
        if panel.alphaValue < 1 { panel.alphaValue = 1 }
    }

    private func reposition() {
        guard let panel, let anchor = anchorView, anchor.window != nil, contentSize.width > 1 else { return }
        let size = contentSize
        let anchorRect = anchorScreenRect(anchor)
        let screen = anchor.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? anchorRect
        let margin: CGFloat = 28
        let visibleWidth = size.width - margin * 2
        let visibleHeight = size.height - margin * 2
        let gap: CGFloat = 8

        let visibleX = min(max(anchorRect.midX - visibleWidth / 2, screen.minX + 8), max(screen.minX + 8, screen.maxX - visibleWidth - 8))
        let aboveBottom = anchorRect.maxY + gap
        let belowBottom = anchorRect.minY - gap - visibleHeight
        let visibleBottom: CGFloat
        if aboveBottom + visibleHeight <= screen.maxY - 8 {
            visibleBottom = aboveBottom
        } else {
            visibleBottom = belowBottom
        }
        let clampedBottom = min(max(visibleBottom, screen.minY + 8), max(screen.minY + 8, screen.maxY - visibleHeight - 8))
        panel.setFrame(NSRect(x: visibleX - margin, y: clampedBottom - margin, width: size.width, height: size.height), display: true)
    }

    private func anchorScreenRect(_ anchor: NSView) -> NSRect {
        guard let window = anchor.window else { return .zero }
        return window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
    }

    private func installMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.hide(notify: true, restoreFocus: false) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            var result: NSEvent? = event
            MainActor.assumeIsolated {
                if let self { result = self.handleLocalEvent(event) }
            }
            return result
        }
    }

    private func removeMonitors() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        guard let panel else { return event }
        if event.window === panel {
            if event.type == .keyDown, event.keyCode == 53 {
                dismiss()
                return nil
            }
            return event
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown {
            if let anchor = anchorView, let window = anchor.window, event.window === window {
                let point = window.convertToScreen(NSRect(origin: event.locationInWindow, size: .zero)).origin
                if anchorScreenRect(anchor).insetBy(dx: -2, dy: -2).contains(point) { return event }
            }
            dismiss()
        }
        return event
    }
}
