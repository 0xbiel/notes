import SwiftUI
import AppKit
import UniformTypeIdentifiers
import LectureCore

/// Names the library item a sidebar row shows. The pointer controller reads
/// these to resolve the row under the pointer; the marker takes no events.
struct LibraryRowMarker: NSViewRepresentable {
    let item: NotebookSidebarSelection
    func makeNSView(context: Context) -> Bridge { let view = Bridge(); view.item = item; return view }
    func updateNSView(_ view: Bridge, context: Context) { view.item = item }
    @MainActor private static func marker(in view: NSView) -> Bridge? {
        guard !view.isHidden else { return nil }
        if let marker = view as? Bridge { return marker }
        for child in view.subviews {
            if let marker = marker(in: child) { return marker }
        }
        return nil
    }

    @MainActor static func item(at row: Int, in table: NSTableView) -> NotebookSidebarSelection? {
        guard row >= 0, row < table.numberOfRows,
              let view = table.rowView(atRow: row, makeIfNecessary: false) else { return nil }
        return marker(in: view)?.item
    }

    @MainActor static func items(in table: NSTableView) -> [Int: NotebookSidebarSelection] {
        var items: [Int: NotebookSidebarSelection] = [:]
        table.enumerateAvailableRowViews { view, row in
            if let marker = marker(in: view) { items[row] = marker.item }
        }
        return items
    }

    /// Where the row's icon and name end, in table coordinates.
    @MainActor static func labelEnd(row: Int, in table: NSTableView) -> CGFloat? {
        guard let view = table.rowView(atRow: row, makeIfNecessary: false), let marker = marker(in: view) else { return nil }
        return table.convert(marker.bounds, from: marker).maxX
    }

    final class Bridge: NSView {
        var item: NotebookSidebarSelection = .note("")
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Where a drag would land: the folder or notebook owning the hovered row,
/// with the rows of that container for the highlight.
struct LibraryDropDestination: Equatable {
    var directory: String
    var notebookID: String
    var rows: ClosedRange<Int>
    var container: NotebookSidebarSelection

    @MainActor static func resolve(row: Int, in outline: NSOutlineView, model: Workbench) -> LibraryDropDestination? {
        guard let item = LibraryRowMarker.item(at: row, in: outline),
              let native = outline.item(atRow: row) else { return nil }
        let directory: String, owner: Notebook?, nativeContainer: Any
        switch item {
        case .notebook(let id):
            guard let notebook = model.notebooks.first(where: { $0.id == id }) else { return nil }
            directory = notebook.rootPrefix
            owner = notebook
            nativeContainer = native
        case .folder(let path):
            directory = path
            owner = model.projects?.owner(of: path + "/placeholder")
            nativeContainer = native
        case .note(let path):
            // A document row stands for the container that holds it.
            guard let parent = outline.parent(forItem: native) else { return nil }
            directory = String(path[..<(path.lastIndex(of: "/") ?? path.startIndex)])
            owner = model.projects?.owner(of: path)
            nativeContainer = parent
        }
        guard let owner, owner.archivedAt == nil else { return nil }
        let first = outline.row(forItem: nativeContainer)
        guard first >= 0 else { return nil }
        let last = lastRow(in: outline, below: nativeContainer, first: first)
        let container: NotebookSidebarSelection = directory == owner.rootPrefix ? .notebook(owner.id) : .folder(directory)
        return .init(directory: directory, notebookID: owner.id, rows: first...last, container: container)
    }

    /// The next sibling (or uncle) starts immediately after this subtree.
    @MainActor private static func lastRow(in outline: NSOutlineView, below item: Any, first: Int) -> Int {
        var current = item
        while true {
            let parent = outline.parent(forItem: current)
            let index = outline.childIndex(forItem: current)
            let count = outline.numberOfChildren(ofItem: parent)
            guard index >= 0, index < count else { break }
            if index + 1 < count {
                guard let next = outline.child(index + 1, ofItem: parent) else { break }
                let row = outline.row(forItem: next)
                if row > first { return row - 1 }
                break
            }
            guard let parent else { return outline.numberOfRows - 1 }
            current = parent
        }
        let level = outline.level(forRow: first)
        var last = first
        while last + 1 < outline.numberOfRows, outline.level(forRow: last + 1) > level { last += 1 }
        return last
    }
}

struct LibraryPointerPress {
    /// Nil for a press on the empty area below the rows.
    let item: NotebookSidebarSelection?
    let row: Int
    let origin: NSPoint
    let wasSelected: Bool
    let modifiers: NSEvent.ModifierFlags
    /// Set once the pointer leaves the click threshold and the drag begins.
    var items: Set<NotebookSidebarSelection>?
    var destination: LibraryDropDestination?
    /// A press beside the name sweeps a selection over the rows instead of moving them.
    var sweeps = false
    var sweeping = false
    var base: Set<NotebookSidebarSelection> = []
    /// Rows the marquee has met; the list only keeps views for rows on screen.
    var seen: [Int: NotebookSidebarSelection] = [:]
    var sweepSelection: Set<NotebookSidebarSelection> = []
    var markerViewport = NSRect.null
    var markerRows = -1
    var sourceRow: Int?
    var hoverTarget: NotebookSidebarSelection?
    var hoverStart: TimeInterval = 0
}

/// The label that follows the pointer while documents or a notebook move.
struct LibraryDragChip: View {
    let symbol: String
    let title: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(title).font(.callout).lineLimit(1).truncationMode(.middle)
        }.padding(.horizontal, 10).frame(height: 30).frame(maxWidth: 230)
            .modifier(NotebookInputSurface(radius: 8, floating: true))
            .fixedSize().padding(LibraryDragChip.margin)
    }
    /// Room for the surface shadow inside the hosting view.
    static let margin: CGFloat = 16
    static func describe(_ items: Set<NotebookSidebarSelection>, model: Workbench) -> LibraryDragChip {
        func name(_ path: String) -> String { let name = URL(fileURLWithPath: path).lastPathComponent; return name.hasSuffix(".md") ? String(name.dropLast(3)) : name }
        if items.count > 1 {
            let english = UserDefaults.standard.string(forKey: "notes.language") == "en"
            return .init(symbol: "square.on.square", title: "\(items.count) " + (english ? "items" : "elementos"))
        }
        switch items.first {
        case .folder(let path): return .init(symbol: "folder", title: name(path))
        case .notebook(let id): return .init(symbol: "book.closed.fill", title: model.activeNotebooks.first { $0.id == id }?.name ?? "")
        case .note(let path): return .init(symbol: LibraryFileIcon.symbol(path), title: name(path))
        case nil: return .init(symbol: "doc", title: "")
        }
    }
}

/// One controller owns clicks and drags on sidebar rows. Taking the mouse-down
/// keeps the native table out of its own tracking loop, so a press can still
/// become a drag and a group survives a press on one of its rows.
extension NeutralSidebarSelection.SelectionBridge {
    private func headers(_ outline: NSOutlineView, _ model: Workbench) -> [NotebookPointerReorder.Header] {
        let roots = (0..<outline.numberOfRows).filter { outline.level(forRow: $0) == 0 }
        let ids = model.activeNotebooks.map(\.id)
        guard roots.count == ids.count, outline.numberOfRows > 0 else { return [] }
        let end = outline.rect(ofRow: outline.numberOfRows - 1).maxY
        return zip(ids, roots).map { .init(id: $0.0, rect: outline.rect(ofRow: $0.1), subtreeEnd: end) }
    }

    func cancelPointer() {
        if model?.documentDropPreview != nil { model?.documentDropPreview = nil }
        pointer.cancel(); press = nil; lastDrag = nil
        dragNotebookHeaders = []
        dragTimer?.invalidate(); dragTimer = nil
        dragChip?.removeFromSuperview(); dragChip = nil
        selectionOverlay?.insertionY = nil; selectionOverlay?.pressedRow = nil; selectionOverlay?.dropRows = nil; selectionOverlay?.marquee = nil
        selectionOverlay?.sweptRows = nil
        if model?.libraryExpandRequest != nil { model?.libraryExpandRequest = nil }
    }

    func handlePointer(_ event: NSEvent) -> NSEvent? {
        guard let outline = table as? NSOutlineView, let model, let window = outline.window else { return event }
        let active = press != nil || pointer.source != nil
        if event.type == .keyDown {
            guard active, event.keyCode == 53 else { return event }
            cancelPointer(); return nil
        }
        guard event.window === window else { return event }
        let point = outline.convert(event.locationInWindow, from: nil)
        switch event.type {
        case .leftMouseDown:
            cancelPointer()
            guard window.attachedSheet == nil, !event.modifierFlags.contains(.control), outline.visibleRect.contains(point),
                  let hit = (window.contentView?.superview ?? window.contentView)?.hitTest(event.locationInWindow), hit === outline || hit.isDescendant(of: outline) else { return event }
            let row = outline.row(at: point)
            let modifiers = event.modifierFlags.intersection([.command, .shift])
            guard row >= 0 else {
                window.makeFirstResponder(outline); sidebarFocused = true
                press = .init(item: nil, row: row, origin: point, wasSelected: false, modifiers: modifiers, sweeps: true, base: modifiers.isEmpty ? [] : model.librarySelections)
                refresh(); return nil
            }
            guard let item = LibraryRowMarker.item(at: row, in: outline) else { return event }
            // The disclosure arrow stays native.
            let arrow = outline.frameOfOutlineCell(atRow: row)
            guard arrow.isEmpty || point.x < arrow.minX - 3 || point.x > arrow.maxX + 3 else { return event }
            window.makeFirstResponder(outline)
            sidebarFocused = true
            if case .notebook(let id) = item { pointer.begin(id: id, at: point); refresh(); return nil }
            let selected = outline.isRowSelected(row)
            press = .init(item: item, row: row, origin: point, wasSelected: selected, modifiers: modifiers)
            if let end = LibraryRowMarker.labelEnd(row: row, in: outline), point.x > end + 10 {
                press?.sweeps = true
                press?.base = modifiers.isEmpty ? [] : model.librarySelections
            }
            if modifiers.contains(.shift) {
                let documents = outline.selectedRowIndexes.filter { outline.level(forRow: $0) > 0 }
                let anchor = anchorRow.flatMap { documents.contains($0) ? $0 : nil } ?? documents.first ?? row
                let rows = (min(anchor, row)...max(anchor, row)).filter { outline.level(forRow: $0) > 0 }
                let known = LibraryRowMarker.items(in: outline), range = rows.compactMap { known[$0] }
                // The model selects directly; rows scrolled out of view have no item to read, so the list selects those.
                if range.count == rows.count { model.selectLibraryGroup(Set(range)) } else { outline.selectRowIndexes(IndexSet(rows), byExtendingSelection: false) }
                anchorRow = anchor
            } else {
                // Removing a row or reducing a group waits for mouse-up: the press may start a drag.
                if modifiers.contains(.command), !selected { model.toggleLibrarySelection(item) }
                anchorRow = row
            }
            selectionOverlay?.pressedRow = row
            refresh()
            return nil
        case .leftMouseDragged:
            guard active else { return event }
            lastDrag = event
            if pointer.source != nil {
                if dragNotebookHeaders.isEmpty { dragNotebookHeaders = headers(outline, model) }
                updateNotebookDrag(at: event.locationInWindow)
                if pointer.dragging, let id = pointer.source { beginDrag([.notebook(id)], model: model, window: window) }
                moveChip(to: event.locationInWindow)
                return nil
            }
            guard var press else { return nil }
            if press.sweeps {
                guard press.sweeping || hypot(point.x - press.origin.x, point.y - press.origin.y) >= 4 else { return nil }
                if !press.sweeping { press.sweeping = true; self.press = press; startDragTimer() }
                updateSweep(at: event.locationInWindow)
                return nil
            }
            if press.items == nil, let item = press.item {
                let document: Bool = if case .note = item { true } else { false }
                guard model.canManageFiles || document, hypot(point.x - press.origin.x, point.y - press.origin.y) >= 4 else { return nil }
                let group = model.librarySelections.filter { if case .notebook = $0 { false } else { true } }
                press.items = group.contains(item) && (press.wasSelected || press.modifiers.contains(.command)) ? group : [item]
                self.press = press
                beginDrag(press.items!, model: model, window: window)
            }
            updateDrag(at: event.locationInWindow)
            return nil
        case .leftMouseUp:
            guard active else { return event }
            if pointer.source != nil {
                if pointer.dragging { dragNotebookHeaders = headers(outline, model) }
                updateNotebookDrag(at: event.locationInWindow)
                let result = pointer.finish()
                cancelPointer()
                switch result {
                case .click(let id): model.openNotebook(id)
                case .move(let id, let target, let after): model.reorderNotebook(id, relativeTo: target, after: after)
                case nil: break
                }
                return nil
            }
            guard let finished = press else { return nil }
            if finished.sweeping { updateSweep(at: event.locationInWindow) }
            if finished.items != nil { updateDrag(at: event.locationInWindow) }
            let press = self.press ?? finished
            let paneTarget = model.documentDropPreview
            cancelPointer()
            if press.sweeping {
                model.selectLibraryGroup(press.sweepSelection)
                refresh()
                return nil
            }
            guard let item = press.item else { refresh(); return nil }
            if let items = press.items {
                if let paneTarget { model.openLibraryDocuments(items, at: paneTarget) }
                else if let destination = press.destination { model.moveLibraryItems(items, into: destination.directory, notebookID: destination.notebookID) }
            } else if press.modifiers.contains(.command) {
                if press.wasSelected { model.toggleLibrarySelection(item) }
            } else if !press.modifiers.contains(.shift), model.librarySelections != [item] || model.librarySelection != item {
                model.setLibrarySelections([item])
            }
            refresh()
            return nil
        default: return event
        }
    }

    private func beginDrag(_ items: Set<NotebookSidebarSelection>, model: Workbench, window: NSWindow) {
        guard dragChip == nil, let content = window.contentView else { return }
        let chip = NSHostingView(rootView: LibraryDragChip.describe(items, model: model))
        chip.frame.size = chip.fittingSize
        content.addSubview(chip, positioned: .above, relativeTo: nil)
        dragChip = chip
        startDragTimer()
    }

    /// Keeps scrolling and spring-loading alive while the pointer rests.
    private func startDragTimer() {
        guard dragTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.dragTick() } }
        RunLoop.main.add(timer, forMode: .common)
        dragTimer = timer
    }

    private func moveChip(to location: NSPoint) {
        guard let chip = dragChip, let content = chip.superview else { return }
        let point = content.convert(location, from: nil), margin = LibraryDragChip.margin
        chip.frame.origin = NSPoint(x: point.x + 12 - margin, y: content.isFlipped ? point.y + 6 - margin : point.y - 6 + margin - chip.frame.height)
    }

    private func dragTick() {
        guard let outline = table as? NSOutlineView, let location = lastDrag?.locationInWindow else { return }
        scrollDuringDrag(outline, at: outline.convert(location, from: nil))
        if pointer.source != nil { updateNotebookDrag(at: location); return }
        if press?.sweeping == true { updateSweep(at: location); return }
        guard press?.items != nil else { return }
        updateDrag(at: location)
        guard let press, let target = press.hoverTarget, let row = press.destination?.rows.lowerBound,
              ProcessInfo.processInfo.systemUptime - press.hoverStart >= 0.6, let native = outline.item(atRow: row),
              outline.isExpandable(native), !outline.isItemExpanded(native), model?.libraryExpandRequest != target else { return }
        model?.libraryExpandRequest = target
    }

    private func updateNotebookDrag(at location: NSPoint) {
        guard let outline = table as? NSOutlineView else { return }
        let point = outline.convert(location, from: nil)
        pointer.move(to: point, headers: dragNotebookHeaders, inside: outline.visibleRect.intersection(outline.bounds).contains(point))
        selectionOverlay?.insertionY = pointer.insertionY
    }

    private func scrollDuringDrag(_ outline: NSOutlineView, at point: NSPoint) {
        let viewport = outline.visibleRect.intersection(outline.bounds)
        guard !viewport.isEmpty, point.x >= viewport.minX, point.x <= viewport.maxX,
              point.y >= viewport.minY - 24, point.y <= viewport.maxY + 24,
              let scroll = outline.enclosingScrollView else { return }
        let edge = min(28, viewport.height / 3)
        let top = min(24, max(0, viewport.minY + edge - point.y))
        let bottom = min(24, max(0, point.y - viewport.maxY + edge))
        guard top != bottom else { return }
        let clip = scroll.contentView
        let next = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: bottom - top)).origin
        guard next != clip.bounds.origin else { return }
        clip.scroll(to: next)
        scroll.reflectScrolledClipView(clip)
    }

    /// Selects the document and folder rows the marquee crosses.
    private func updateSweep(at location: NSPoint) {
        guard let outline = table as? NSOutlineView, var press else { return }
        let point = outline.convert(location, from: nil)
        let marquee = NSRect(x: min(point.x, press.origin.x), y: min(point.y, press.origin.y), width: abs(point.x - press.origin.x), height: max(1, abs(point.y - press.origin.y)))
        selectionOverlay?.marquee = marquee
        selectionOverlay?.pressedRow = nil
        if press.markerRows != outline.numberOfRows { press.seen.removeAll() }
        refreshMarkers(&press, in: outline, viewport: outline.visibleRect)
        let crossed = outline.rows(in: NSRect(x: 0, y: marquee.minY, width: outline.bounds.width, height: marquee.height))
        let items = press.seen.compactMap { NSLocationInRange($0.key, crossed) ? $0.value : nil }
        press.sweepSelection = press.base.union(items).filter { if case .notebook = $0 { false } else { true } }
        selectionOverlay?.sweptRows = IndexSet(press.seen.compactMap { press.sweepSelection.contains($0.value) ? $0.key : nil })
        self.press = press
        if press.row >= 0 { anchorRow = press.row }
    }

    private func updateDrag(at location: NSPoint) {
        guard let outline = table as? NSOutlineView, let model, var press, let items = press.items else { return }
        let point = outline.convert(location, from: nil)
        let viewport = outline.visibleRect.intersection(outline.bounds)
        let inside = viewport.contains(point)
        let documentsOnly = items.allSatisfy { if case .note = $0 { true } else { false } }
        if !inside, documentsOnly, let window = outline.window {
            model.previewDocumentDrop(at: location, in: window)
        } else if model.documentDropPreview != nil { model.documentDropPreview = nil }
        var destination: LibraryDropDestination?
        if inside, model.canManageFiles {
            destination = LibraryDropDestination.resolve(row: outline.row(at: point), in: outline, model: model)
        }
        if let found = destination, !model.libraryMoveIsUseful(items, into: found.directory) { destination = nil }
        if destination?.container != press.hoverTarget {
            press.hoverTarget = destination?.container
            press.hoverStart = ProcessInfo.processInfo.systemUptime
        }
        press.destination = destination
        refreshMarkers(&press, in: outline, viewport: viewport)
        self.press = press
        selectionOverlay?.dropRows = destination?.rows
        // Rows shift when a folder springs open.
        selectionOverlay?.pressedRow = press.sourceRow
        moveChip(to: location)
    }

    private func refreshMarkers(_ press: inout LibraryPointerPress, in outline: NSOutlineView, viewport: NSRect) {
        guard press.markerRows != outline.numberOfRows || press.markerViewport != viewport else { return }
        let markers = LibraryRowMarker.items(in: outline)
        if press.sweeping { press.seen.merge(markers) { _, latest in latest } }
        press.sourceRow = markers.first { $0.value == press.item }?.key
        press.markerRows = outline.numberOfRows
        press.markerViewport = viewport
    }
}

/// Files dragged in from Finder import into the folder or notebook they land on.
struct LibraryDropTarget: ViewModifier {
    @ObservedObject var model: Workbench
    let directory: String
    let notebookID: String
    let item: NotebookSidebarSelection
    @Binding var active: NotebookSidebarSelection?
    @State private var targeted = false
    func body(content: Content) -> some View {
        content
            .onDrop(of: [UTType.fileURL.identifier], isTargeted: $targeted) { providers in
                clearHighlight()
                guard model.canManageFiles, !notebookID.isEmpty else { return false }
                let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
                for provider in files {
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                        guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else { return }
                        Task { @MainActor in model.importLibraryFiles([url], into: directory, notebookID: notebookID) }
                    }
                }
                return !files.isEmpty
            }
            .onChange(of: targeted) { _, hovered in
                if hovered && model.canManageFiles && !notebookID.isEmpty { active = item }
                else { clearHighlight() }
            }
            .onDisappear { clearHighlight() }
    }

    private func clearHighlight() {
        if active == item { active = nil }
    }
}
