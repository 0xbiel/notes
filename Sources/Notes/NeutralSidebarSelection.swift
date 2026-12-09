import SwiftUI
import AppKit

@MainActor enum SidebarScrollActivity {
    private final class Activity {
        var idleAt: TimeInterval = 0
    }

    private static let activity = NSMapTable<NSWindow, Activity>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    static func record(in window: NSWindow) {
        let current: Activity
        if let existing = activity.object(forKey: window) {
            current = existing
        } else {
            current = Activity()
            activity.setObject(current, forKey: window)
        }
        current.idleAt = ProcessInfo.processInfo.systemUptime + 0.1
    }

    static func delayRemaining(in window: NSWindow?) -> TimeInterval {
        guard let window, let current = activity.object(forKey: window) else { return 0 }
        return max(0, current.idleAt - ProcessInfo.processInfo.systemUptime)
    }
}

/// Draw selection on the entire native row, including the disclosure arrow.
/// The native table still owns keyboard navigation and accessibility selection.
struct NeutralSidebarSelection: NSViewRepresentable {
    var model: Workbench? = nil
    var externalDrop: NotebookSidebarSelection? = nil
    @AppStorage("notes.accent") private var accent = ""
    func makeNSView(context: Context) -> SelectionBridge { SelectionBridge() }
    func updateNSView(_ view: SelectionBridge, context: Context) {
        view.model = model
        view.externalDrop = externalDrop
        view.accent = NSColor(NotebookAccent.color(accent))
        view.connect()
        if view.window == nil { DispatchQueue.main.async { [weak view] in view?.connect() } }
    }
    static func dismantleNSView(_ view: SelectionBridge, coordinator: ()) { view.disconnect() }

    final class SelectionBridge: NSView {
        weak var model: Workbench?
        var externalDrop: NotebookSidebarSelection?
        var accent = NSColor.controlAccentColor
        private(set) weak var table: NSTableView?
        private var monitor: Any?
        private var observers: [NSObjectProtocol] = []
        var sidebarFocused = false
        private(set) var selectionOverlay: SelectionOverlay?
        private var pointerMonitor: Any?
        private var styleObservation: NSKeyValueObservation?
        private var sidebarScrollY: CGFloat?
        private let neutralSelection = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor.labelColor.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.13)
        }
        // Pointer state, driven by the library pointer extension.
        var pointer = NotebookPointerReorder()
        var press: LibraryPointerPress?
        var anchorRow: Int?
        var dragChip: NSView?
        var dragTimer: Timer?
        var lastDrag: NSEvent?
        var dragNotebookHeaders: [NotebookPointerReorder.Header] = []
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); connect() }
        func connect() {
            if table == nil {
                func tables(in root: NSView) -> [NSTableView] {
                    if let table = root as? NSTableView { return [table] }
                    return root.subviews.flatMap { tables(in: $0) }
                }
                var parent = superview
                while let container = parent {
                    if let found = tables(in: container).first { table = found; break }
                    parent = container.superview
                }
            }
            guard let table else { return }
            if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
            if styleObservation == nil {
                // SwiftUI restores the native source-list highlight when it re-renders the List
                // (hovering any control triggers that), which flashes over our overlay.
                styleObservation = table.observe(\.selectionHighlightStyle) { table, _ in
                    if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
                }
            }
            if let outline = table as? NSOutlineView {
                if outline.indentationPerLevel != 18 { outline.indentationPerLevel = 18 }
                if !outline.indentationMarkerFollowsCell { outline.indentationMarkerFollowsCell = true }
            }
            if selectionOverlay?.superview !== table {
                selectionOverlay?.removeFromSuperview()
                let overlay = SelectionOverlay(table: table)
                overlay.frame = table.bounds
                overlay.autoresizingMask = [.width, .height]
                table.addSubview(overlay, positioned: .below, relativeTo: nil)
                selectionOverlay = overlay
                table.postsFrameChangedNotifications = true
                table.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
            }
            if monitor == nil {
                sidebarScrollY = table.enclosingScrollView?.contentView.bounds.minY
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                    MainActor.assumeIsolated {
                        guard let self, let table = self.table else { return }
                        if event.type == .leftMouseDown || event.type == .rightMouseDown {
                            self.sidebarFocused = event.window === table.window && table.visibleRect.contains(table.convert(event.locationInWindow, from: nil))
                        }
                        let keyboard = event.type == .keyDown
                        DispatchQueue.main.async { [weak self] in
                            if keyboard, let self, let table = self.table, let responder = table.window?.firstResponder as? NSView {
                                self.sidebarFocused = responder === table || responder.isDescendant(of: table)
                            }
                            self?.refresh()
                        }
                    }
                    return event
                }
                let watched: [(Notification.Name, AnyObject?)] = [
                    (NSTableView.selectionDidChangeNotification, table),
                    (NSOutlineView.selectionDidChangeNotification, table),
                    (NSWindow.didBecomeKeyNotification, table.window),
                    (NSWindow.didResignKeyNotification, table.window),
                    (NSWindow.didResizeNotification, table.window),
                    (NSView.frameDidChangeNotification, table),
                    (NSView.boundsDidChangeNotification, table.enclosingScrollView?.contentView)
                ]
                for (name, object) in watched where object != nil {
                    observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated {
                            if name == NSView.boundsDidChangeNotification {
                                if let self, let clip = self.table?.enclosingScrollView?.contentView, let window = clip.window {
                                    let y = clip.bounds.minY
                                    if let previous = self.sidebarScrollY, y != previous {
                                        SidebarScrollActivity.record(in: window)
                                    }
                                    self.sidebarScrollY = y
                                }
                                if self?.externalDrop != nil { self?.refreshExternalDrop() }
                                self?.selectionOverlay?.invalidateExposedRows()
                                return
                            }
                            if name == NSWindow.didResignKeyNotification { self?.cancelPointer() }
                            self?.refresh()
                        }
                    })
                }
            }
            if pointerMonitor == nil, model != nil {
                pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
                    let consumed = MainActor.assumeIsolated { self?.handlePointer(event) == nil }
                    return consumed ? nil : event
                }
            }
            refresh()
        }
        func refresh() {
            guard let table else { return }
            if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
            guard let overlay = selectionOverlay else { return }
            // One stable drawing surface survives native row reuse and live resizing.
            // Avoid assigning animated row backgrounds after every SwiftUI layout.
            if overlay.frame != table.bounds { overlay.frame = table.bounds }
            overlay.lineColor = accent
            overlay.selectionColor = sidebarFocused && table.window?.isKeyWindow == true
                ? accent.withAlphaComponent(0.28) : neutralSelection
            refreshExternalDrop()
            overlay.invalidateVisibleRows()
        }
        func refreshExternalDrop() {
            guard let externalDrop, let model, model.canManageFiles, let outline = table as? NSOutlineView,
                  let row = LibraryRowMarker.items(in: outline).first(where: { $0.value == externalDrop })?.key else {
                selectionOverlay?.externalDropRows = nil
                return
            }
            selectionOverlay?.externalDropRows = LibraryDropDestination.resolve(row: row, in: outline, model: model)?.rows
        }
        func disconnect() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
            pointerMonitor = nil
            cancelPointer()
            selectionOverlay?.removeFromSuperview(); selectionOverlay = nil
            styleObservation = nil
            sidebarScrollY = nil
            monitor = nil; observers = []; table = nil
        }
    }
    final class SelectionOverlay: NSView {
        weak var table: NSTableView?
        private var lastVisibleRect = NSRect.null
        var insertionY: CGFloat? { didSet { if insertionY != oldValue { invalidateVisibleRows() } } }
        /// The row under a press that is not selected yet.
        var pressedRow: Int? { didSet { if pressedRow != oldValue { invalidateVisibleRows() } } }
        /// The folder or notebook rows that would receive the dragged items.
        /// The rectangle swept while selecting rows by dragging.
        var marquee: NSRect? { didSet { if marquee != oldValue { invalidateVisibleRows() } } }
        var dropRows: ClosedRange<Int>? { didSet { if dropRows != oldValue { invalidateVisibleRows() } } }
        var externalDropRows: ClosedRange<Int>? { didSet { if externalDropRows != oldValue { invalidateVisibleRows() } } }
        var sweptRows: IndexSet? { didSet { if sweptRows != oldValue { invalidateVisibleRows() } } }
        var lineColor = NSColor.controlAccentColor
        var selectionColor = NSColor.labelColor.withAlphaComponent(0.09)
        init(table: NSTableView) { self.table = table; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            invalidateVisibleRows()
        }
        func invalidateVisibleRows() {
            lastVisibleRect = visibleRect
            setNeedsDisplay(lastVisibleRect)
        }
        func invalidateExposedRows() {
            let visible = visibleRect
            let exposed = Self.exposedRects(from: lastVisibleRect, to: visible)
            lastVisibleRect = visible
            // The overlay scrolls with the table. Preserve its overlapping pixels.
            for rect in exposed { setNeedsDisplay(rect) }
        }
        static func exposedRects(from previous: NSRect, to visible: NSRect) -> [NSRect] {
            guard !visible.isEmpty, visible != previous else { return [] }
            let retained = visible.intersection(previous)
            guard !retained.isEmpty else { return [visible] }
            return [
                NSRect(x: visible.minX, y: visible.minY, width: visible.width, height: retained.minY - visible.minY),
                NSRect(x: visible.minX, y: retained.maxY, width: visible.width, height: visible.maxY - retained.maxY),
                NSRect(x: visible.minX, y: retained.minY, width: retained.minX - visible.minX, height: retained.height),
                NSRect(x: retained.maxX, y: retained.minY, width: visible.maxX - retained.maxX, height: retained.height)
            ].filter { !$0.isEmpty }
        }
        func selectionRect(forRow index: Int) -> NSRect {
            guard let table else { return .zero }
            return convert(table.rect(ofRow: index), from: table).insetBy(dx: 8, dy: 1)
        }
        override func draw(_ dirtyRect: NSRect) {
            guard let table else { return }
            let selectedRows = sweptRows ?? table.selectedRowIndexes
            if let y = insertionY {
                lineColor.setFill()
                NSBezierPath(roundedRect: NSRect(x: 8, y: y - 1, width: max(0, bounds.width - 16), height: 2), xRadius: 1, yRadius: 1).fill()
            }
            if let rows = dropRows ?? externalDropRows, rows.upperBound < table.numberOfRows {
                let rect = selectionRect(forRow: rows.lowerBound).union(selectionRect(forRow: rows.upperBound))
                lineColor.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
                lineColor.withAlphaComponent(0.7).setStroke()
                let border = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 6.25, yRadius: 6.25)
                border.lineWidth = 1.5; border.stroke()
            }
            if let row = pressedRow, row < table.numberOfRows, !selectedRows.contains(row) {
                NSColor.labelColor.withAlphaComponent(0.07).setFill()
                NSBezierPath(roundedRect: selectionRect(forRow: row), xRadius: 7, yRadius: 7).fill()
            }
            let rows = table.rows(in: table.convert(dirtyRect, from: self))
            if rows.location != NSNotFound && rows.length > 0 {
                selectionColor.setFill()
                for range in selectedRows.rangeView(of: rows.location..<NSMaxRange(rows)) {
                    for index in range {
                        let rect = selectionRect(forRow: index)
                        if rect.intersects(dirtyRect) { NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill() }
                    }
                }
            }
            if let marquee {
                let rect = convert(marquee, from: table).insetBy(dx: 0.5, dy: 0.5)
                lineColor.withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
                lineColor.withAlphaComponent(0.55).setStroke()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).stroke()
            }
        }
    }

}
