import AppKit
import SwiftUI
import LectureCore

private struct MarkdownRangeIndex {
    private let ranges: [NSRange]
    private let furthestEnd: [Int]

    init(_ ranges: [NSRange] = []) {
        self.ranges = ranges.sorted { $0.location < $1.location }
        var end = 0
        furthestEnd = self.ranges.map { range in
            end = max(end, NSMaxRange(range))
            return end
        }
    }

    static func contains(_ selection: NSRange, in context: NSRange) -> Bool {
        guard selection.location != NSNotFound else { return false }
        if selection.length == 0 {
            return selection.location >= context.location && selection.location <= NSMaxRange(context)
        }
        return NSIntersectionRange(selection, context).length > 0
    }

    func candidates(in range: NSRange) -> ArraySlice<NSRange> {
        guard range.location != NSNotFound else { return [] }
        var lower = 0, upper = furthestEnd.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if furthestEnd[middle] < range.location { lower = middle + 1 }
            else { upper = middle }
        }
        let start = lower
        upper = ranges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if ranges[middle].location <= NSMaxRange(range) { lower = middle + 1 }
            else { upper = middle }
        }
        return ranges[start..<lower]
    }

    func overlaps(_ range: NSRange) -> Bool {
        candidates(in: range).contains { NSIntersectionRange($0, range).length > 0 }
    }

    func contains(_ location: Int) -> Bool {
        candidates(in: NSRange(location: location, length: 0)).contains { NSLocationInRange(location, $0) }
    }

    func visible(at selection: NSRange) -> [NSRange] {
        candidates(in: selection).filter { Self.contains(selection, in: $0) }
    }
}

@MainActor private final class FoldingLayoutManager: NSLayoutManager, @preconcurrency NSLayoutManagerDelegate {
    var math: [Int: RenderedMarkdownMath] = [:]
    var images: [Int: RenderedMarkdownImage] = [:]
    var html: [Int: RenderedMarkdownHTML] = [:]
    private var foldedLength = 0
    private var foldedIndex = MarkdownRangeIndex()
    var foldedRanges: [NSRange] = [] {
        didSet {
            guard foldedRanges != oldValue else { return }
            foldedIndex = MarkdownRangeIndex(foldedRanges)
            guard let textStorage else { return }
            // Only what was folded or unfolded is laid out again, not the whole note.
            // A fold that an edit merely moved along with its text is unchanged.
            let full = NSRange(location: 0, length: textStorage.length)
            let shift = full.length - foldedLength
            foldedLength = full.length
            let old = Set(oldValue), new = Set(foldedRanges)
            let removed = old.filter { !new.contains($0) && !new.contains(NSRange(location: $0.location + shift, length: $0.length)) }
            let added = new.filter { !old.contains($0) && !old.contains(NSRange(location: $0.location - shift, length: $0.length)) }
            for range in removed.union(added) {
                let range = NSIntersectionRange(range, full)
                guard range.length > 0 else { continue }
                invalidateGlyphs(forCharacterRange: range, changeInLength: 0, actualCharacterRange: nil)
                invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
            }
        }
    }

    override init() {
        super.init()
        delegate = self
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>, properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes charIndexes: UnsafePointer<Int>, font aFont: NSFont, forGlyphRange glyphRange: NSRange) -> Int {
        guard !foldedRanges.isEmpty || !math.isEmpty || !images.isEmpty || !html.isEmpty else { return 0 }
        var properties = Array(UnsafeBufferPointer(start: props, count: glyphRange.length))
        var changed = false
        for index in properties.indices {
            if math[charIndexes[index]] != nil || images[charIndexes[index]] != nil || html[charIndexes[index]] != nil { properties[index] = .controlCharacter; changed = true }
            else if foldedIndex.contains(charIndexes[index]) { properties[index].insert(.null); changed = true }
        }
        guard changed else { return 0 }
        properties.withUnsafeBufferPointer { buffer in
            layoutManager.setGlyphs(glyphs, properties: buffer.baseAddress!, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
        }
        return glyphRange.length
    }
    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction, forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        math[charIndex] == nil && images[charIndex] == nil && html[charIndex] == nil ? action : .whitespace
    }
    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int, for textContainer: NSTextContainer, proposedLineFragment proposedRect: NSRect, glyphPosition: NSPoint, characterIndex charIndex: Int) -> NSRect {
        if let block = html[charIndex] { return NSRect(origin: .zero, size: block.size) }
        if let image = images[charIndex] { return NSRect(origin: .zero, size: image.size) }
        guard let render = math[charIndex] else { return .zero }
        return NSRect(x: 0, y: -render.descent, width: render.size.width + 2, height: render.size.height)
    }

}

@MainActor final class MarkdownScrollView: NSScrollView {
    let sectionState = MarkdownSectionState()
    private var sectionHost: MarkdownSectionHostingView?
    private var sectionGeneration = -1, sectionStyle = -1
    private weak var sectionView: MarkdownTextView?
    private var sectionPositions: [CGFloat] = []
    private var sectionLayout = NSSize.zero
    private var sectionRefreshPending = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let host = MarkdownSectionHostingView(rootView: MarkdownSectionIndicator(state: sectionState))
        host.setAccessibilityIdentifier("document.sectionIndicator")
        addSubview(host)
        sectionHost = host
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(sectionBoundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        sectionState.navigate = { [weak self] section in self?.navigate(to: section) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func sectionBoundsChanged() { scheduleSectionRefresh() }

    func scheduleSectionRefresh() {
        guard !sectionRefreshPending else { return }
        sectionRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sectionRefreshPending = false
            self.refreshSectionIndicator()
        }
    }

    func refreshSectionIndicator() {
        guard let view = documentView as? MarkdownTextView,
              let manager = view.layoutManager, let container = view.textContainer else {
            sectionHost?.isHidden = true; return
        }
        // Scrolling reuses the measured headings; they move only with the text or its layout.
        let stale = sectionGeneration != view.sourceGeneration || sectionView !== view
        sectionView = view
        if stale { sectionState.sections = MarkdownSection.parse(view.string) }
        sectionHost?.isHidden = sectionState.sections.isEmpty
        if sectionState.accent != view.taskAccent { sectionState.accent = view.taskAccent }
        if stale || sectionStyle != view.styleGeneration || sectionLayout != view.frame.size || sectionPositions.count != sectionState.sections.count {
            if !sectionState.sections.isEmpty { manager.ensureLayout(for: container) }
            sectionGeneration = view.sourceGeneration; sectionStyle = view.styleGeneration; sectionLayout = view.frame.size
            sectionPositions = sectionState.sections.map { sectionY($0, view: view) }
        }
        let positions = sectionPositions
        let top = contentView.bounds.minY + 32
        let atBottom = contentView.bounds.minY > 0 && contentView.bounds.maxY >= view.frame.height - 1
        let current = atBottom ? sectionState.sections.last : (positions.lastIndex { $0 <= top }.map { sectionState.sections[$0] } ?? sectionState.sections.first)
        if sectionState.currentID != current?.id { sectionState.currentID = current?.id }
        let visible = MarkdownSectionNavigation.visibleIDs(sections: sectionState.sections, positions: positions,
                                                          documentHeight: view.frame.height, viewport: contentView.bounds)
        if sectionState.visibleIDs != visible { sectionState.visibleIDs = visible }
        positionSectionIndicator()
    }

    private func sectionY(_ section: MarkdownSection, view: MarkdownTextView) -> CGFloat {
        guard let manager = view.layoutManager else { return 0 }
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: section.range.location, length: 1), actualCharacterRange: nil)
        return manager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil).minY + view.textContainerOrigin.y
    }

    func navigate(to section: MarkdownSection) {
        guard let view = documentView as? MarkdownTextView else { return }
        let y = max(0, sectionY(section, view: view) - 28)
        let maxY = max(0, view.frame.height - contentView.bounds.height + contentInsets.bottom)
        contentView.scroll(to: NSPoint(x: contentView.bounds.minX, y: min(y, maxY)))
        reflectScrolledClipView(contentView)
        refreshSectionIndicator()
    }

    private func positionSectionIndicator() {
        let available = max(0, bounds.height - contentInsets.bottom)
        let height = min(max(112, CGFloat(sectionState.overview.count) * 11 + 47), min(280, available))
        let y = (available - height) / 2 + (isFlipped ? 0 : contentInsets.bottom)
        sectionHost?.frame = NSRect(x: bounds.maxX - 302, y: y, width: 280, height: height)
    }

    private var pendingOrigin: NSPoint?
    private var restoring = false
    private var restorationGeneration = 0

    func restoreScroll(to origin: NSPoint, replacingPending: Bool) {
        if replacingPending || pendingOrigin == nil { pendingOrigin = origin }
        restorationGeneration += 1
        let generation = restorationGeneration
        needsLayout = true
        layoutSubtreeIfNeeded()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.restorationGeneration == generation else { return }
            if self.applyPendingScroll() { self.pendingOrigin = nil }
        }
    }

    override func layout() {
        super.layout()
        _ = applyPendingScroll()
        positionSectionIndicator()
        scheduleSectionRefresh()
    }

    @discardableResult private func applyPendingScroll() -> Bool {
        guard !restoring, let origin = pendingOrigin,
              contentSize.width > 0, contentSize.height > 0,
              let view = documentView as? MarkdownTextView else { return false }
        restoring = true
        view.frame.size.width = contentSize.width
        if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
        view.sizeToFit()
        view.setFrameOrigin(.zero)
        contentView.scroll(to: origin)
        reflectScrolledClipView(contentView)
        restoring = false
        return true
    }
}

/// The NSTextStorage always contains exact Markdown. Presentation changes only
/// attributes; it never replaces characters with a rendered representation.
struct LiveMarkdownEditor: NSViewRepresentable {
    var documentID: String
    var text: String
    var editing: Bool
    var heading: String? = nil
    var bottomInset: CGFloat = 0
    var imageDirectory: URL? = nil
    var imageRoot: URL? = nil
    var importImage: ((Data, String) throws -> URL)? = nil
    var onChange: (String) -> Void
    var onLink: (URL) -> Void
    var onTaskToggle: ((String) -> Void)? = nil
    @AppStorage("notes.accent") private var storedAccent = ""
    @AppStorage("notes.documentWidth") private var storedWidth = "wide"

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = MarkdownScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(self, scroll: scroll)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        // Each note retains its own undo manager, selection and scroll position.
        var editors: [String: MarkdownTextView] = [:]
        var currentID: String?
        var owner: LiveMarkdownEditor?
        var changing = false
        var lastHeading: String?
        func update(_ owner: LiveMarkdownEditor, scroll: NSScrollView) {
            if currentID != owner.documentID || !owner.editing { (scroll.documentView as? MarkdownTextView)?.finishInlineTableCell() }
            self.owner = owner
            scroll.automaticallyAdjustsContentInsets = false
            let switching = currentID != owner.documentID
            let previousOrigin = scroll.contentView.bounds.origin
            let view: MarkdownTextView
            if let existing = editors[owner.documentID] { view = existing }
            else {
                view = MarkdownTextView(frame: scroll.bounds)
                view.delegate = self
                view.string = owner.text
                editors[owner.documentID] = view
            }
            if switching {
                if let previous = scroll.documentView as? MarkdownTextView { previous.savedScroll = scroll.contentView.bounds.origin }
                // Fence off late callbacks from the outgoing text view before detaching it.
                currentID = owner.documentID
                scroll.documentView = view
                lastHeading = nil
                view.frame.size.width = scroll.contentSize.width
            }
            // Never replace marked text during an input-method composition.
            if view.string != owner.text && !view.hasMarkedText() {
                changing = true
                view.finishInlineTableCell()
                view.tableSelection = nil
                let selection = view.selectedRange()
                view.string = owner.text
                view.setSelectedRange(NSRange(location: min(selection.location, view.string.utf16.count), length: 0))
                view.undoManager?.removeAllActions()
                changing = false
            }
            view.isEditable = owner.editing
            view.imageDirectory = owner.imageDirectory
            view.imageRoot = owner.imageRoot
            view.importImage = owner.importImage
            view.liveEditing = owner.editing
            view.setAccessibilityLabel(owner.editing ? "Editar nota, vista previa Markdown" : "Ver nota")
            view.openLink = owner.onLink
            view.readingWidth = DocumentReadingWidth(rawValue: owner.storedWidth) ?? .wide
            view.taskAccent = NSColor(NotebookAccent.color(owner.storedAccent))
            view.didToggleTask = { [weak self, weak view] in
                guard let self, let view, let currentID = self.currentID, self.editors[currentID] === view else { return }
                self.owner?.onTaskToggle?(view.string)
            }
            view.renderMarkdown()
            // Attach and lay out the flipped text view before adjusting insets.
            // Otherwise an initially empty clip view can open a long note halfway down.
            let insetChanged = scroll.contentInsets.bottom != owner.bottomInset
            if insetChanged { scroll.contentInsets.bottom = owner.bottomInset }
            if switching || insetChanged {
                let origin = switching ? view.savedScroll : previousOrigin
                if let markdown = scroll as? MarkdownScrollView { markdown.restoreScroll(to: origin, replacingPending: switching) }
                else {
                    if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
                    view.sizeToFit()
                    view.setFrameOrigin(.zero)
                    scroll.contentView.scroll(to: origin)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            if let heading = owner.heading, lastHeading != heading {
                let pattern = "(?m)^#{1,6}[ \t]+" + NSRegularExpression.escapedPattern(for: heading) + "[ \t]*$"
                if let match = (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: view.string, range: NSRange(location: 0, length: view.string.utf16.count)) {
                    view.scrollRangeToVisible(match.range)
                    lastHeading = heading
                }
            } else if owner.heading == nil { lastHeading = nil }
        }
        func textDidChange(_ notification: Notification) {
            guard !changing, let view = notification.object as? MarkdownTextView,
                  let currentID, editors[currentID] === view else { return }
            // Publish even marked text so switching documents cannot lose input.
            owner?.onChange(view.string)
            view.renderMarkdown()
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard !changing, let view = notification.object as? MarkdownTextView,
                  let currentID, editors[currentID] === view else { return }
            view.renderMarkdown()
        }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL { owner?.onLink(url) }
            else if let value = link as? String, let url = URL(string: value) { owner?.onLink(url) }
            return true // All links go through the existing privacy-aware router.
        }
    }
}

@MainActor final class MarkdownTextView: NSTextView, @preconcurrency NSTextStorageDelegate {
    private struct CodeBlock {
        let id: String
        let range: NSRange
        let opening: NSRange
        let body: NSRange
        let closing: NSRange?
        let language: String
    }

    struct TaskItem {
        let marker: NSRange
        let state: NSRange
        let content: NSRange
        let indent: CGFloat
        let checked: Bool
    }
    private(set) var taskItems: [TaskItem] = []
    var readingWidth = DocumentReadingWidth.wide {
        didSet {
            guard readingWidth != oldValue else { return }
            updateReadingInsets()
            renderedSource = nil; renderMarkdown()
        }
    }
    private func updateReadingInsets() {
        let inset = paperHeight == nil ? readingWidth.horizontalInset(viewport: frame.width) : 0
        let size = NSSize(width: inset, height: paperHeight == nil ? 28 : 0)
        if textContainerInset != size { textContainerInset = size }
    }
    var taskAccent = NSColor.controlAccentColor {
        didSet {
            guard taskAccent != oldValue else { return }
            // NSTextView's link attributes override the text-storage foreground.
            linkTextAttributes = [.foregroundColor: taskAccent, .underlineStyle: NSUnderlineStyle.single.rawValue]
            insertionPointColor = taskAccent
            renderedSource = nil; renderMarkdown()
            needsDisplay = true
        }
    }
    var didToggleTask: (() -> Void)?
    var liveEditing = true
    var paperHeight: CGFloat? {
        didSet {
            updateReadingInsets()
            renderedSource = nil
        }
    }
    private(set) var paperHeadingRanges: [NSRange] = []
    var paperPages: [NSRect]?
    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        guard let paperPages else { return super.knowsPageRange(range) }
        range.pointee = NSRange(location: 1, length: paperPages.count)
        return true
    }
    override func rectForPage(_ page: Int) -> NSRect {
        guard let paperPages else { return super.rectForPage(page) }
        return paperPages.indices.contains(page - 1) ? paperPages[page - 1] : .zero
    }
    var rendersEmbeddedHTML = true
    var savedScroll = NSPoint.zero
    var openLink: ((URL) -> Void)?
    private var styling = false
    private var renderedSource: String?
    /// Advances when source changes can affect the document outline.
    private(set) var sourceGeneration = 0
    /// Advances whenever a render changes how any paragraph looks.
    private(set) var styleGeneration = 0
    private var renderedSelection = NSRange(location: NSNotFound, length: 0)
    private var renderedEditing = false
    private var selectionContexts = MarkdownRangeIndex()
    private static var lineRegexes: [String: NSRegularExpression] = [:]
    private static let escapedPunctuation = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~".utf16)
    private static let markdownPunctuation = CharacterSet(charactersIn: "\\#>!*_~`<[]|$-")
    private var plainTailStart: Int?
    private enum SourceEdit {
        case single(range: NSRange, delta: Int)
        case multiple
    }
    private var pendingSourceEdit: SourceEdit?
    private var codeBlocks: [CodeBlock] = []
    private var inlineCode: [NSRange] = []
    private(set) var tableBlocks: [MarkdownTableBlock] = []
    var imageDirectory: URL? { didSet { if imageDirectory != oldValue { renderedSource = nil } } }
    var imageRoot: URL? { didSet { if imageRoot != oldValue { renderedSource = nil } } }
    private(set) var renderedImages: [RenderedMarkdownImage] = []
    private(set) var renderedHTML: [RenderedMarkdownHTML] = []
    var paperHTML: [Int: MarkdownPaperHTML] = [:]
    private var htmlSupportRanges: [NSRange] = []
    private var pendingHTMLHeights: Set<ObjectIdentifier> = []
    private var updatingHTMLHeights = false
    private var htmlStartupScheduled = false
    var selectedImageLocation: Int?
    var importImage: ((Data, String) throws -> URL)?
    private var imageViews: [MarkdownImageView] = []
    private(set) var renderedMath: [RenderedMarkdownMath] = []
    private(set) var renderedRules: [NSRange] = []
    private(set) var renderedTables: [RenderedMarkdownTable] = []
    var contextTable: MarkdownTableBlock?
    var contextTableSource = ""
    var contextTableCell: (row: Int, column: Int)?
    var inlineTableCell: InlineTableCellEdit?
    var tableControls: [NSButton] = []
    var tableSelection: TableCellSelection?
    private var collapsedBlocks: Set<String> = []
    private let documentUndo = UndoManager()
    override var undoManager: UndoManager? { documentUndo }

    override convenience init(frame: NSRect) {
        let storage = NSTextStorage()
        let layout = FoldingLayoutManager()
        let container = NSTextContainer(containerSize: NSSize(width: frame.width, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout); layout.addTextContainer(container)
        self.init(frame: frame, textContainer: container)
        storage.delegate = self
        registerForDraggedTypes([.fileURL, .png, .tiff])
        isRichText = false
        allowsUndo = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        container.widthTracksTextView = true
        textContainerInset = NSSize(width: frame.width < 600 ? 22 : 40, height: 28)
        drawsBackground = false
        font = .systemFont(ofSize: 16)
        textColor = .labelColor
        linkTextAttributes = [.foregroundColor: taskAccent, .underlineStyle: NSUnderlineStyle.single.rawValue]
        insertionPointColor = taskAccent
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticLinkDetectionEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
    }
    override func setFrameSize(_ newSize: NSSize) {
        let changedWidth = frame.width != newSize.width
        super.setFrameSize(newSize)
        updateReadingInsets()
        if changedWidth { renderedSource = nil; renderMarkdown() }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderedSource = nil
        renderMarkdown()
    }
    private func blockRect(_ block: CodeBlock) -> NSRect? {
        guard block.range.length > 0, let layoutManager, let textContainer else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyphs = layoutManager.glyphRange(forCharacterRange: block.range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let first = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let last = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
        let origin = textContainerOrigin
        return NSRect(x: origin.x, y: origin.y + first.minY,
                      width: textContainer.size.width, height: last.maxY - first.minY)
    }

    private func foldedRange(for block: CodeBlock) -> NSRange? {
        guard block.body.length > 0 else { return nil }
        return block.body
    }

    func toggleCodeBlock(at index: Int) {
        guard codeBlocks.indices.contains(index), let folded = foldedRange(for: codeBlocks[index]), folded.length > 0 else { return }
        let block = codeBlocks[index]
        let id = block.id
        if collapsedBlocks.contains(id) {
            collapsedBlocks.remove(id)
        } else {
            let selection = selectedRange()
            if selection.location != NSNotFound &&
                (NSIntersectionRange(selection, block.range).length > 0 ||
                 (selection.length == 0 && selection.location >= block.range.location && selection.location < NSMaxRange(block.range))) {
                let afterBlock = min((string as NSString).length, NSMaxRange(block.range) + 1)
                setSelectedRange(NSRange(location: afterBlock, length: 0))
            }
            collapsedBlocks.insert(id)
        }
        renderedSource = nil
        renderMarkdown()
        (layoutManager as? FoldingLayoutManager)?.foldedRanges = codeBlocks.compactMap {
            collapsedBlocks.contains($0.id) ? foldedRange(for: $0) : nil
        } + renderedTables.compactMap(\.foldedRange) + renderedMath.map(\.foldedRange) + renderedImages.map(\.foldedRange) + renderedHTML.map(\.foldedRange) + htmlSupportRanges
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func mouseDown(with event: NSEvent) {
        selectedImageLocation = nil; updateImageSelection()
        finishInlineTableCell()
        let point = convert(event.locationInWindow, from: nil)
        // A click on a link inside a table follows it; while editing, a plain click selects the cell and Command-click follows.
        if !isEditable || event.modifierFlags.contains(.command), let hit = tableCell(at: point), let rect = tableRect(hit.table),
           let url = hit.table.layout.link(at: NSPoint(x: point.x - rect.minX, y: point.y - rect.minY)) { openLink?(url); return }
        if isEditable, let hit = tableCell(at: point) {
            selectTableCell(hit.table, cellIndex: hit.index, extending: event.modifierFlags.contains(.shift))
            window?.makeFirstResponder(self)
            if event.clickCount > 1 { beginInlineTableCell(hit.table, cellIndex: hit.index) }; return
        }
        tableSelection = nil; needsDisplay = true
        if let index = taskItems.indices.first(where: { taskRect(taskItems[$0])?.insetBy(dx: -4, dy: -4).contains(point) == true }) {
            toggleTask(at: index); return
        }
        for (index, block) in codeBlocks.enumerated() {
            guard let card = blockRect(block) else { continue }
            let compact = collapsedBlocks.contains(block.id) && foldedRange(for: block)?.location == block.body.location
            let shift = compact ? max(0, (card.height - 35) / 2) : 0
            let header = NSRect(x: liveEditing ? card.maxX - 36 : card.minX, y: card.minY + shift,
                                width: liveEditing ? 36 : card.width, height: 35)
            if header.contains(point) { toggleCodeBlock(at: index); return }
        }
        super.mouseDown(with: event)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !hasMarkedText() {
            for task in taskItems { if let rect = taskRect(task) { addCursorRect(rect.insetBy(dx: -4, dy: -4), cursor: .pointingHand) } }
        }
        for block in codeBlocks {
            guard let card = blockRect(block) else { continue }
            let compact = collapsedBlocks.contains(block.id) && foldedRange(for: block)?.location == block.body.location
            let shift = compact ? max(0, (card.height - 35) / 2) : 0
            addCursorRect(NSRect(x: liveEditing ? card.maxX - 36 : card.minX, y: card.minY + shift,
                                 width: liveEditing ? 36 : card.width, height: 35), cursor: .pointingHand)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let codeFill = NSColor.textBackgroundColor.blended(withFraction: 0.07, of: .labelColor) ?? .controlBackgroundColor
        let codeBorder = NSColor.separatorColor.withAlphaComponent(0.42)
        if let layoutManager, let textContainer {
            for range in inlineCode {
                let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer) { rect, _ in
                    // Keep the card within the normal line height, including wrapped snippets.
                    let height = min(rect.height, layoutManager.defaultLineHeight(for: .monospacedSystemFont(ofSize: 14, weight: .regular)) + 2)
                    let card = NSRect(x: rect.minX + self.textContainerOrigin.x - 3,
                        y: rect.midY + self.textContainerOrigin.y - height / 2, width: rect.width + 6, height: height)
                    guard card.intersects(dirtyRect) else { return }
                    let path = NSBezierPath(roundedRect: card, xRadius: 4, yRadius: 4)
                    codeFill.setFill(); path.fill()
                    codeBorder.setStroke(); path.lineWidth = 0.7; path.stroke()
                }
            }
            for block in codeBlocks {
                guard let card = blockRect(block) else { continue }
                guard card.intersects(dirtyRect) else { continue }
                let path = NSBezierPath(roundedRect: card.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
                codeFill.setFill()
                path.fill()
                codeBorder.setStroke()
                path.lineWidth = 1
                path.stroke()
                let label = (block.language.isEmpty ? "TEXT" : block.language.uppercased()) as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                    .foregroundColor: NSColor.tertiaryLabelColor
                ]
                let selection = selectedRange()
                let editingFence = !collapsedBlocks.contains(block.id) && liveEditing && selection.location != NSNotFound &&
                    (NSIntersectionRange(selection, block.opening).length > 0 ||
                     (selection.length == 0 && selection.location >= block.opening.location && selection.location <= NSMaxRange(block.opening)))
                let folded = collapsedBlocks.contains(block.id) ? foldedRange(for: block) : nil
                let compact = folded?.location == block.body.location
                let headerShift = compact ? max(0, (card.height - 35) / 2) : 0
                let headerY = card.minY + 9 + headerShift + (compact ? 2 : 0)
                let labelX = editingFence ? card.maxX - label.size(withAttributes: attributes).width - 42 : card.minX + 15
                label.draw(at: NSPoint(x: labelX, y: headerY), withAttributes: attributes)
                if paperHeight == nil {
                    let chevron = (collapsedBlocks.contains(block.id) ? "›" : "⌄") as NSString
                    chevron.draw(at: NSPoint(x: card.maxX - 27, y: card.minY + 6 + headerShift), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 18, weight: .medium),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ])
                }
                var suffixX = card.maxX - 43
                if let folded, !editingFence {
                    let hidden = (string as NSString).substring(with: folded)
                    let lineCount = hidden.components(separatedBy: "\n").count - (hidden.hasSuffix("\n") ? 1 : 0)
                    let remainingLines = max(0, lineCount - 1)
                    if remainingLines > 0 {
                        let suffix = "… +\(remainingLines)" as NSString
                        suffixX -= suffix.size(withAttributes: attributes).width
                        suffix.draw(at: NSPoint(x: suffixX, y: headerY), withAttributes: attributes)
                    }
                }
                if compact && !editingFence {
                    let preview = (string as NSString).substring(with: block.body).components(separatedBy: "\n")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first(where: { !$0.isEmpty }) ?? ""
                    let style = NSMutableParagraphStyle()
                    style.lineBreakMode = .byClipping
                    (preview as NSString).draw(in: NSRect(x: card.minX + 90, y: headerY,
                                                        width: max(0, suffixX - card.minX - 100), height: 18), withAttributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .paragraphStyle: style
                    ])
                }
            }
        }
        super.draw(dirtyRect)
        positionImageViews()
        positionHTMLViews()
        for range in renderedRules {
            guard let rect = thematicRuleRect(range), rect.intersects(dirtyRect) else { continue }
            NSColor.separatorColor.setFill()
            rect.fill()
        }
        for render in renderedMath {
            if let rect = mathRect(render), rect.intersects(dirtyRect) {
                render.image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
        let paperClip = NSPrintOperation.current.flatMap { operation -> NSRect? in
            guard let pages = paperPages, pages.indices.contains(operation.currentPage - 1) else { return nil }
            return pages[operation.currentPage - 1]
        }
        if let paperClip, let layoutManager, let context = NSGraphicsContext.current?.cgContext {
            for (location, render) in paperHTML {
                let glyph = layoutManager.glyphIndexForCharacter(at: location)
                let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let rect = NSRect(x: textContainerOrigin.x + line.minX, y: textContainerOrigin.y + line.minY,
                                  width: render.size.width, height: render.size.height)
                if rect.intersects(paperClip) { render.draw(in: rect, context: context) }
            }
        }
        let tableClip = paperClip ?? dirtyRect
        for table in renderedTables {
            if let rect = tableRect(table), rect.intersects(tableClip) {
                table.layout.draw(at: rect.origin, dirtyRect: tableClip, isPaper: paperClip != nil)
                drawTableSelection(table, at: rect)
            }
        }
        for task in taskItems {
            guard let rect = taskRect(task), rect.intersects(dirtyRect) else { continue }
            let box = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
            if task.checked { taskAccent.setFill(); box.fill() }
            else { NSColor.secondaryLabelColor.setStroke(); box.lineWidth = 1.3; box.stroke() }
            if task.checked {
                let check = NSBezierPath(); check.move(to: NSPoint(x: rect.minX + 3, y: rect.midY))
                check.line(to: NSPoint(x: rect.minX + 6, y: rect.maxY - 3))
                check.line(to: NSPoint(x: rect.maxX - 3, y: rect.minY + 3))
                NSColor.white.setStroke(); check.lineWidth = 1.7; check.lineCapStyle = .round; check.stroke()
            }
        }
    }
    func thematicRuleRect(_ range: NSRange) -> NSRect? {
        guard let manager = layoutManager, let container = textContainer else { return nil }
        manager.ensureLayout(for: container)
        let glyph = manager.glyphIndexForCharacter(at: range.location)
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return NSRect(x: textContainerOrigin.x + line.minX + container.lineFragmentPadding,
                      y: textContainerOrigin.y + line.midY,
                      width: max(0, line.width - 2 * container.lineFragmentPadding), height: 1)
    }
    func mathRect(_ render: RenderedMarkdownMath) -> NSRect? {
        guard let manager = layoutManager, let container = textContainer else { return nil }
        manager.ensureLayout(for: container)
        let glyph = manager.glyphIndexForCharacter(at: render.span.range.location)
        let line = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let location = manager.location(forGlyphAt: glyph)
        let y = render.span.display ? max(0, (line.height - render.size.height) / 2) : max(0, min(location.y - render.ascent, line.height - render.size.height))
        return NSRect(x: textContainerOrigin.x + line.minX + location.x,
                      y: textContainerOrigin.y + line.minY + y,
                      width: render.size.width, height: render.size.height)
    }
    private func taskRect(_ item: TaskItem) -> NSRect? {
        guard let layoutManager, let textContainer, item.content.location < (string as NSString).length else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyph = layoutManager.glyphIndexForCharacter(at: item.content.location)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return NSRect(x: textContainerOrigin.x + item.indent, y: textContainerOrigin.y + line.minY + 4, width: 14, height: 14)
    }
    @objc func toggleMarkdownTask(_ sender: Any?) {
        let location = selectedRange().location
        if let index = taskItems.firstIndex(where: { NSLocationInRange(location, NSRange(location: $0.marker.location, length: NSMaxRange($0.content) - $0.marker.location + 1)) }) { toggleTask(at: index) }
    }
    func toggleTask(at index: Int) {
        guard !hasMarkedText(), taskItems.indices.contains(index) else { return }
        let wasEditable = isEditable
        isEditable = true
        defer { isEditable = wasEditable }
        let item = taskItems[index]
        breakUndoCoalescing()
        insertText(item.checked ? " " : "x", replacementRange: item.state)
        breakUndoCoalescing()
        renderedSource = nil; renderMarkdown()
        didToggleTask?()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, isEditable else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
        case ("b", [.command]): toggleMarkdownBold(nil); return true
        case ("i", [.command]): toggleMarkdownItalic(nil); return true
        case ("k", [.command, .shift]): toggleMarkdownCode(nil); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }
    @objc func toggleMarkdownBold(_ sender: Any?) { toggleMarker("**") }
    @objc func toggleMarkdownItalic(_ sender: Any?) { toggleMarker("*") }
    @objc func toggleMarkdownCode(_ sender: Any?) { toggleMarker("`") }
    private func toggleMarker(_ marker: String) {
        guard isEditable, !hasMarkedText() else { return }
        let selection = selectedRange()
        let ns = string as NSString
        let count = marker.utf16.count
        guard selection.location != NSNotFound, NSMaxRange(selection) <= ns.length else { return }
        breakUndoCoalescing()
        if selection.location >= count, NSMaxRange(selection) + count <= ns.length,
           ns.substring(with: NSRange(location: selection.location - count, length: count)) == marker,
           ns.substring(with: NSRange(location: NSMaxRange(selection), length: count)) == marker {
            insertText(ns.substring(with: selection), replacementRange: NSRange(location: selection.location - count, length: selection.length + count * 2))
            setSelectedRange(NSRange(location: selection.location - count, length: selection.length))
        } else {
            insertText(marker + ns.substring(with: selection) + marker, replacementRange: selection)
            setSelectedRange(NSRange(location: selection.location + count, length: selection.length))
        }
        breakUndoCoalescing()
    }
    @objc func undo(_ sender: Any?) { if isEditable { documentUndo.undo() } }
    @objc func redo(_ sender: Any?) { if isEditable { documentUndo.redo() } }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)), selectedImageLocation != nil || selectedTableText() != nil { return true }
        if item.action == #selector(undo(_:)) { return isEditable && documentUndo.canUndo }
        if item.action == #selector(redo(_:)) { return isEditable && documentUndo.canRedo }
        if item.action == #selector(visualTableMenuAction(_:)) || item.action == #selector(insertMarkdownTable(_:)) || item.action == #selector(editMarkdownTable(_:)) { return isEditable && !hasMarkedText() }
        return super.validateUserInterfaceItem(item)
    }
    override func paste(_ sender: Any?) {
        if insertImages(from: .general) { return }
        selectedImageLocation = nil; updateImageSelection()
        if tableSelection != nil { if !pasteTableCells(NSPasteboard.general.string(forType: .string) ?? "") { NSSound.beep() }; return }; pasteAsPlainText(sender)
    }
    override func copy(_ sender: Any?) {
        if selectedImageLocation != nil { copySelectedImage(); return }
        if let text = selectedTableText() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) } else { super.copy(sender) }
    }
    override func mouseDragged(with event: NSEvent) {
        if tableSelection != nil, let hit = tableCell(at: convert(event.locationInWindow, from: nil)) { selectTableCell(hit.table, cellIndex: hit.index, extending: true) } else if tableSelection == nil { super.mouseDragged(with: event) }
    }
    override func keyDown(with event: NSEvent) {
        if selectedImageLocation != nil {
            if event.keyCode == 51 || event.keyCode == 117 { removeSelectedImage(); return }
            let image = renderedImages.first { $0.range.location == selectedImageLocation }
            selectedImageLocation = nil; updateImageSelection()
            if event.keyCode == 53 { return }
            if let image { setSelectedRange(NSRange(location: min(string.utf16.count, NSMaxRange(image.range) + 1), length: 0)) }
        }
        if handleTableKey(event) { return }; super.keyDown(with: event)
    }
    override func cut(_ sender: Any?) {
        if selectedImageLocation != nil { copySelectedImage(); removeSelectedImage() } else { super.cut(sender) }
    }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if isEditable && DocumentImageInput.containsImage(sender.draggingPasteboard) { return .copy }
        if sender.draggingPasteboard.availableType(from: [.fileURL]) != nil { return [] }
        return super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if DocumentImageInput.containsImage(sender.draggingPasteboard) {
            return insertImages(from: sender.draggingPasteboard, at: characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil)))
        }
        if sender.draggingPasteboard.availableType(from: [.fileURL]) != nil { return false }
        return super.performDragOperation(sender)
    }
    func tableRect(_ table: RenderedMarkdownTable) -> NSRect? {
        guard let layoutManager, let textContainer, table.firstLine.location < (string as NSString).length else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let glyph = layoutManager.glyphIndexForCharacter(at: table.firstLine.location)
        let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return NSRect(x: textContainerOrigin.x, y: textContainerOrigin.y + line.minY + 4, width: table.layout.width, height: table.layout.height)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        finishInlineTableCell()
        let menu = super.menu(for: event) ?? NSMenu()
        guard isEditable, !hasMarkedText() else { return menu }
        let point = convert(event.locationInWindow, from: nil)
        contextTable = renderedTables.first(where: { tableRect($0)?.contains(point) == true })?.block
            ?? tableBlocks.first(where: { NSLocationInRange(characterIndexForInsertion(at: point), $0.range) })
        contextTableSource = string
        contextTableCell = tableCell(at: point).map { hit in
            selectTableCell(hit.table, cellIndex: hit.index, extending: false)
            let cell = hit.table.block.table.cells[hit.index]; return (cell.row, cell.column)
        }
        menu.addItem(.separator())
        let english = UserDefaults.standard.string(forKey: "notes.language") == "en"
        if contextTable != nil {
            addVisualTableMenuItems(to: menu)
            let edit = NSMenuItem(title: english ? "Edit table…" : "Editar tabla…", action: #selector(editMarkdownTable(_:)), keyEquivalent: "")
            edit.target = self; menu.addItem(edit)
        }
        let insert = NSMenuItem(title: english ? "Insert table…" : "Insertar tabla…", action: #selector(insertMarkdownTable(_:)), keyEquivalent: "")
        insert.target = self; menu.addItem(insert)
        return menu
    }
    @objc func insertMarkdownTable(_ sender: Any?) { presentTableEditor(nil) }
    @objc func editMarkdownTable(_ sender: Any?) {
        let table = contextTable ?? tableBlocks.first(where: { NSLocationInRange(selectedRange().location, $0.range) })
        if let table { presentTableEditor(table) }
    }
    private func presentTableEditor(_ block: MarkdownTableBlock?) {
        guard isEditable, !hasMarkedText(), let window, window.attachedSheet == nil else { return }
        let original = string, range = block?.range ?? selectedRange()
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let initialRow = block == nil ? 0 : min(contextTableCell?.row ?? tableSelection?.row ?? 0, (block?.table.rows ?? 1) - 1)
        let initialColumn = block == nil ? 0 : min(contextTableCell?.column ?? tableSelection?.column ?? 0, (block?.table.columns ?? 1) - 1)
        panel.contentView = NSHostingView(rootView: MarkdownTableEditingSheet(table: block?.table ?? MarkdownTable(), save: { [weak self, weak panel] table in
            guard let self, let panel else { return }
            guard self.applyMarkdownTable(table, replacing: range, expectedSource: original, inserting: block == nil) else { NSSound.beep(); return }
            window.endSheet(panel); panel.close(); panel.contentView = nil
        }, cancel: { [weak panel] in if let panel { window.endSheet(panel); panel.close(); panel.contentView = nil } }, selectedRow: initialRow, selectedColumn: initialColumn))
        window.beginSheet(panel)
    }
    @discardableResult func applyMarkdownTable(_ table: MarkdownTable, replacing range: NSRange, expectedSource: String, inserting: Bool) -> Bool {
        guard isEditable, !hasMarkedText(), string == expectedSource, range.location != NSNotFound, NSMaxRange(range) <= (string as NSString).length else { return false }
        let text = inserting ? "\n\n" + table.source + "\n\n" : table.source + (NSMaxRange(range) == (string as NSString).length ? "\n\n" : "")
        breakUndoCoalescing(); documentUndo.beginUndoGrouping(); insertText(text, replacementRange: range); documentUndo.endUndoGrouping(); breakUndoCoalescing()
        setSelectedRange(NSRange(location: min((string as NSString).length, range.location + text.utf16.count + 1), length: 0))
        renderedSource = nil; renderMarkdown(); return true
    }
    override func insertNewline(_ sender: Any?) {
        guard !hasMarkedText(), selectedRange().length == 0 else { super.insertNewline(sender); return }
        let source = string as NSString
        let position = selectedRange().location
        let line = source.lineRange(for: NSRange(location: position, length: 0))
        let before = source.substring(with: NSRange(location: line.location, length: position - line.location))
        guard let regex = try? NSRegularExpression(pattern: "^(\\s*)([-+*]|[0-9]+\\.)( \\[[ xX]\\])? +"),
              let match = regex.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)) else { super.insertNewline(sender); return }
        let ns = before as NSString
        if match.range.length == ns.length {
            insertText("", replacementRange: NSRange(location: line.location, length: before.utf16.count))
            return
        }
        let indent = ns.substring(with: match.range(at: 1))
        var marker = ns.substring(with: match.range(at: 2))
        if let number = Int(marker.dropLast()), marker.hasSuffix("."), number < Int.max { marker = "\(number + 1)." }
        let check = match.range(at: 3).location == NSNotFound ? "" : " [ ]"
        insertText("\n" + indent + marker + check + " ", replacementRange: selectedRange())
    }
    private func highlightCode(in range: NSRange, language: String, source: String, storage: NSTextStorage) {
        guard range.length > 0 else { return }
        let kind = language.lowercased()
        guard !kind.isEmpty, !["text", "txt", "plain", "plaintext"].contains(kind) else { return }
        func matches(_ pattern: String) -> [NSTextCheckingResult] {
            Self.lineMatches(pattern, in: source, range: range)
        }
        let keywords: [String]
        switch kind {
        case "swift":
            keywords = ["actor", "as", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "do", "else", "enum", "extension", "false", "for", "func", "guard", "if", "import", "in", "init", "let", "nil", "private", "protocol", "public", "return", "self", "static", "struct", "switch", "throw", "throws", "true", "try", "var", "where", "while"]
        case "js", "jsx", "javascript", "ts", "tsx", "typescript":
            keywords = ["async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do", "else", "export", "extends", "false", "finally", "for", "from", "function", "if", "import", "in", "interface", "let", "new", "null", "of", "return", "static", "super", "switch", "this", "throw", "true", "try", "type", "undefined", "var", "while", "yield"]
        case "py", "python":
            keywords = ["and", "as", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield"]
        case "sh", "bash", "zsh", "shell":
            keywords = ["case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in", "local", "return", "then", "while"]
        case "sql":
            keywords = ["AND", "AS", "BY", "CREATE", "DELETE", "FROM", "GROUP", "INSERT", "INTO", "JOIN", "LIMIT", "NOT", "NULL", "ON", "OR", "ORDER", "SELECT", "SET", "TABLE", "UPDATE", "VALUES", "WHERE"]
        default:
            keywords = []
        }
        let stringPattern = "\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'|`(?:\\\\.|[^`\\\\])*`"
        let strings = matches(stringPattern).map(\.range)
        let commentPattern: String
        switch kind {
        case "py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml": commentPattern = "#[^\\n]*"
        case "sql": commentPattern = "--[^\\n]*|/\\*[\\s\\S]*?\\*/"
        case "html", "xml": commentPattern = "<!--[\\s\\S]*?-->"
        default: commentPattern = "//[^\\n]*|/\\*[\\s\\S]*?\\*/"
        }
        let stringRanges = MarkdownRangeIndex(strings)
        let comments = matches(commentPattern).map(\.range).filter { !stringRanges.contains($0.location) }
        let protected = MarkdownRangeIndex(strings + comments)
        func isPlainCode(_ range: NSRange) -> Bool {
            !protected.overlaps(range)
        }
        if !keywords.isEmpty {
            let pattern = "\\b(?:" + keywords.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")\\b"
            let expression = kind == "sql" ? "(?i)" + pattern : pattern
            for match in matches(expression) where isPlainCode(match.range) {
                storage.addAttributes([.foregroundColor: NSColor.systemBlue, .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold)], range: match.range)
            }
        }
        for match in matches("\\b[0-9]+(?:\\.[0-9]+)?\\b") where isPlainCode(match.range) {
            storage.addAttribute(.foregroundColor, value: NSColor.systemPurple, range: match.range)
        }
        for token in strings {
            storage.addAttribute(.foregroundColor, value: NSColor.systemRed, range: token)
        }
        if kind == "json" {
            for match in matches("\"(?:\\\\.|[^\"\\\\])*\"(?=\\s*:)") {
                storage.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: match.range)
            }
        }
        for comment in comments {
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: comment)
        }
    }
    private static func lineMatches(_ pattern: String, in source: String, range: NSRange) -> [NSTextCheckingResult] {
        if let regex = lineRegexes[pattern] { return regex.matches(in: source, range: range) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
        lineRegexes[pattern] = regex
        return regex.matches(in: source, range: range)
    }

    func textStorage(_ storage: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                     range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        pendingSourceEdit = pendingSourceEdit == nil ? .single(range: range, delta: delta) : .multiple
    }

    private func renderPlainTailEdit(_ edit: SourceEdit?, text: String, active: NSRange, target: NSTextStorage) -> Bool {
        // The text system moves the existing attributes with an edit. A plain edit
        // after the last syntax line leaves every cached Markdown range in place.
        guard let old = renderedSource, let tail = plainTailStart, renderedEditing == liveEditing,
              case let .single(range, delta) = edit, range.location >= tail,
              target.length == (old as NSString).length + delta, NSMaxRange(range) <= target.length,
              selectionContexts.visible(at: renderedSelection) == selectionContexts.visible(at: active) else { return false }
        let source = text as NSString
        guard source.rangeOfCharacter(from: Self.markdownPunctuation, range: range).location == NSNotFound else { return false }
        let paragraph = source.paragraphRange(for: range)
        guard paragraph.location >= tail else { return false }
        renderedSource = text
        renderedSelection = active
        if paragraph.length > 0 {
            documentUndo.disableUndoRegistration()
            target.setAttributes(Self.plainAttributes, range: paragraph)
            documentUndo.enableUndoRegistration()
        }
        typingAttributes = Self.plainAttributes
        return true
    }

    private static let plainAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        return [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }()

    func renderMarkdown() {
        guard !styling, !hasMarkedText(), let target = textStorage else { return }
        let text = string
        let active = liveEditing ? selectedRange() : NSRange(location: NSNotFound, length: 0)
        let sourceEdit = pendingSourceEdit
        pendingSourceEdit = nil
        let sourceChanged = sourceEdit != nil || renderedSource != text
        let unfoldsCode = !collapsedBlocks.isEmpty && codeBlocks.contains {
            collapsedBlocks.contains($0.id) && NSLocationInRange(active.location, $0.body)
        }
        if !sourceChanged && renderedEditing == liveEditing {
            guard renderedSelection != active else { return }
            if !unfoldsCode && selectionContexts.visible(at: renderedSelection) == selectionContexts.visible(at: active) {
                renderedSelection = active
                return
            }
        }
        styling = true
        defer { styling = false; (enclosingScrollView as? MarkdownScrollView)?.scheduleSectionRefresh() }
        if sourceChanged && !unfoldsCode && renderPlainTailEdit(sourceEdit, text: text, active: active, target: target) { return }
        let source = text as NSString
        let full = NSRange(location: 0, length: source.length)
        if sourceChanged { sourceGeneration += 1 }
        renderedSource = text; renderedSelection = active; renderedEditing = liveEditing
        // Styled on a copy and then compared, so moving the caret or typing only
        // touches the paragraphs whose appearance changed. Restyling the note
        // itself would lay out every page again on each keystroke.
        let storage = NSTextStorage(string: text)
        let paper = paperHeight != nil
        let bodySize: CGFloat = paper ? 11 : 16
        let codeSize: CGFloat = paper ? 9.5 : 14
        var plainAttributes = Self.plainAttributes
        if paper {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 2
            plainAttributes[.paragraphStyle] = paragraph
            plainAttributes[.font] = NSFont.systemFont(ofSize: bodySize)
        }
        // Attribute edits are presentation only and never enter the undo stack.
        documentUndo.disableUndoRegistration()
        storage.beginEditing()
        storage.setAttributes(plainAttributes, range: full)
        var contexts: Set<NSRange> = []
        func visible(_ range: NSRange) -> Bool {
            contexts.insert(range)
            return MarkdownRangeIndex.contains(active, in: range)
        }
        func hide(_ range: NSRange, context: NSRange, force: Bool = false) {
            guard range.length > 0, force || !visible(context) else { return }
            storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear], range: range)
        }
        func matches(_ pattern: String) -> [NSTextCheckingResult] {
            Self.lineMatches(pattern, in: text, range: full)
        }
        // Keep the source intact; use paragraph space for the header and inset body.
        var blocks: [CodeBlock] = []
        var occurrences: [String: Int] = [:]
        func codeBlock(range: NSRange, opening: NSRange, body: NSRange, closing: NSRange?, language: String) -> CodeBlock {
            let base = language + "\u{0}" + source.substring(with: body)
            let ordinal = occurrences[base, default: 0]
            occurrences[base] = ordinal + 1
            return CodeBlock(id: base + "\u{0}" + String(ordinal), range: range, opening: opening,
                             body: body, closing: closing, language: language)
        }
        func contains(_ literal: String, caseInsensitive: Bool = false) -> Bool {
            let options: NSString.CompareOptions = caseInsensitive ? [.literal, .caseInsensitive] : .literal
            return source.range(of: literal, options: options).location != NSNotFound
        }
        let hasTags = contains("<")
        let hasFence = contains("```") || contains("~~~")
        let htmlDocument = hasTags || (hasFence && (contains("html-ui", caseInsensitive: true) || contains("notebook-ui", caseInsensitive: true)))
            ? MarkdownHTML.parse(text) : nil
        let htmlRanges = htmlDocument.map { $0.blocks.map(\.range) + $0.supportRanges } ?? []
        let showHTML = !liveEditing && rendersEmbeddedHTML
        let commentRanges = hasTags && contains("<!--") ? MarkdownComments.ranges(in: text) : []
        let excludedFenceRanges = MarkdownRangeIndex(commentRanges + (showHTML ? htmlRanges : []))
        var opening: (offset: Int, length: Int, language: String)?
        var offset = 0
        for line in hasFence ? text.components(separatedBy: "\n") : [] {
            let count = line.utf16.count
            let fence = line.trimmingCharacters(in: .whitespaces)
            if excludedFenceRanges.contains(offset) { offset += count + 1; continue }
            if let start = opening, fence.hasPrefix("```"), String(fence.dropFirst(3)).trimmingCharacters(in: .whitespaces).isEmpty {
                blocks.append(codeBlock(range: NSRange(location: start.offset, length: offset + count - start.offset),
                                        opening: NSRange(location: start.offset, length: start.length),
                                        body: NSRange(location: min(start.offset + start.length + 1, offset), length: max(0, offset - start.offset - start.length - 1)),
                                        closing: NSRange(location: offset, length: count), language: start.language))
                opening = nil
            } else if opening == nil, fence.hasPrefix("```") {
                let language = fence.dropFirst(3).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
                opening = (offset, count, language)
            }
            offset += count + 1
        }
        if let start = opening {
            blocks.append(codeBlock(range: NSRange(location: start.offset, length: source.length - start.offset),
                                    opening: NSRange(location: start.offset, length: start.length),
                                    body: NSRange(location: min(start.offset + start.length + 1, source.length), length: max(0, source.length - start.offset - start.length - 1)),
                                    closing: nil, language: start.language))
        }
        codeBlocks = blocks
        collapsedBlocks = collapsedBlocks.intersection(Set(blocks.map(\.id)))
        if liveEditing, active.location != NSNotFound {
            for block in blocks where collapsedBlocks.contains(block.id) {
                if let folded = foldedRange(for: block), active.location >= folded.location && active.location < NSMaxRange(folded) {
                    collapsedBlocks.remove(block.id)
                }
            }
        }
        let nonTableRanges = commentRanges + htmlRanges
        let nonTableIndex = MarkdownRangeIndex(nonTableRanges)
        tableBlocks = contains("|") || (hasTags && contains("<table", caseInsensitive: true))
            ? MarkdownTables.blocks(in: text).filter { !nonTableIndex.overlaps($0.range) } : []
        renderedTables = []
        for block in tableBlocks {
            let firstLine = NSIntersectionRange(source.lineRange(for: NSRange(location: block.range.location, length: 0)), block.range)
            let containerWidth = textContainer?.size.width ?? frame.width - textContainerInset.width * 2
            let layout = MarkdownTableLayout(table: block.table,
                width: max(80, containerWidth - (liveEditing ? 32 : 0)), accent: taskAccent,
                paperHeight: paperHeight.map { $0 - 12 })
            let bodyStart = min(NSMaxRange(block.range), NSMaxRange(firstLine))
            let folded = NSRange(location: bodyStart, length: NSMaxRange(block.range) - bodyStart)
            renderedTables.append(.init(block: block, firstLine: firstLine, foldedRange: folded.length > 0 ? folded : nil, layout: layout))
            let hidden = NSMutableParagraphStyle(); hidden.minimumLineHeight = 0.01; hidden.maximumLineHeight = 0.01
            storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear, .paragraphStyle: hidden], range: block.range)
            let strut = NSMutableParagraphStyle(); strut.minimumLineHeight = layout.height + (liveEditing ? 44 : 8); strut.maximumLineHeight = strut.minimumLineHeight
            storage.addAttribute(.paragraphStyle, value: strut, range: firstLine)
        }
        let blockRanges = blocks.map(\.range) + nonTableRanges + tableBlocks.map(\.range)
        let blockIndex = MarkdownRangeIndex(blockRanges)
        var mathIndex = MarkdownRangeIndex()
        var inlineCodeRanges: [NSRange] = []
        var inlineCodeIndex = MarkdownRangeIndex()
        func inCode(_ range: NSRange) -> Bool {
            blockIndex.overlaps(range) || inlineCodeIndex.candidates(in: range).contains {
                NSIntersectionRange($0, range).length > 0 && !(range.location < $0.location && NSMaxRange(range) > NSMaxRange($0))
            } || mathIndex.candidates(in: range).contains {
                NSIntersectionRange($0, range).length > 0 && !(range.location <= $0.location && NSMaxRange(range) >= NSMaxRange($0))
            }
        }
        for block in blocks {
            storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular), range: block.range)
            let header = NSMutableParagraphStyle()
            header.firstLineHeadIndent = 15
            header.headIndent = 15
            header.minimumLineHeight = paper ? 24 : 35
            storage.addAttribute(.paragraphStyle, value: header, range: block.opening)
            let body = NSMutableParagraphStyle()
            body.firstLineHeadIndent = 15
            body.headIndent = 15
            body.tailIndent = -15
            body.minimumLineHeight = paper ? 14 : 23
            body.lineSpacing = 2
            if block.body.length > 0 { storage.addAttribute(.paragraphStyle, value: body, range: block.body) }
            if let closing = block.closing {
                let footer = NSMutableParagraphStyle()
                footer.minimumLineHeight = 11
                storage.addAttribute(.paragraphStyle, value: footer, range: closing)
                hide(closing, context: closing, force: collapsedBlocks.contains(block.id))
            }
            hide(block.opening, context: block.opening, force: collapsedBlocks.contains(block.id))
            highlightCode(in: block.body, language: block.language, source: text, storage: storage)
        }
        renderedRules = []
        for match in matches(#"^[ \t]{0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$"#) where !inCode(match.range) && !visible(match.range) {
            hide(match.range, context: match.range)
            let style = NSMutableParagraphStyle(); style.minimumLineHeight = 24; style.maximumLineHeight = 24
            storage.addAttribute(.paragraphStyle, value: style, range: match.range)
            renderedRules.append(match.range)
        }
        taskItems = []
        for match in matches("^([ \\t]*)[-+*][ \\t]+\\[([ xX])\\][ \\t]+(.+)$") where !inCode(match.range) {
            let content = match.range(at: 3)
            let marker = NSRange(location: match.range.location, length: content.location - match.range.location)
            guard !visible(marker) else { continue }
            let indentation = CGFloat(source.substring(with: match.range(at: 1)).replacingOccurrences(of: "\t", with: "    ").count) * 7
            let style = NSMutableParagraphStyle(); style.lineSpacing = 4
            style.firstLineHeadIndent = indentation + 24; style.headIndent = indentation + 24
            storage.addAttribute(.paragraphStyle, value: style, range: match.range)
            hide(marker, context: marker, force: true)
            let checked = source.substring(with: match.range(at: 2)).lowercased() == "x"
            if checked { storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.secondaryLabelColor], range: content) }
            taskItems.append(TaskItem(marker: marker, state: match.range(at: 2), content: content, indent: indentation, checked: checked))
        }
        let english = UserDefaults.standard.string(forKey: "notes.language") == "en"
        setAccessibilityCustomActions(taskItems.enumerated().map { index, task in
            let verb = english ? (task.checked ? "Uncheck" : "Check") : (task.checked ? "Desmarcar" : "Marcar")
            return NSAccessibilityCustomAction(name: verb + " " + source.substring(with: task.content)) { [weak self] in
                guard let self, self.taskItems.indices.contains(index) else { return false }
                self.toggleTask(at: index); return true
            }
        })
        paperHeadingRanges = []
        for match in matches("^(#{1,6})[ \\t]+(.+)$") where !inCode(match.range) {
            let level = match.range(at: 1).length
            let sizes: [CGFloat] = paper ? [22, 17, 14, 12, 11, 11] : [32, 25, 21, 18, 17, 16]
            if paper {
                let style = NSMutableParagraphStyle()
                style.paragraphSpacingBefore = level == 1 ? 10 : 7
                style.paragraphSpacing = 3
                storage.addAttribute(.paragraphStyle, value: style, range: match.range)
                paperHeadingRanges.append(match.range)
            }
            storage.addAttribute(.font, value: NSFont.systemFont(ofSize: sizes[level - 1], weight: .semibold), range: match.range)
            hide(NSRange(location: match.range.location, length: match.range(at: 2).location - match.range.location), context: match.range)
        }
        for match in matches("^>[ \\t]?(.*)$") where !inCode(match.range) {
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range)
            hide(NSRange(location: match.range.location, length: match.range(at: 1).location - match.range.location), context: match.range)
        }
        inlineCode = []
        for match in matches("(?<!\\\\)`([^`\\n]+)`") where !inCode(match.range) {
            let body = match.range(at: 1)
            inlineCode.append(body)
            storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular), range: body)
            hide(NSRange(location: match.range.location, length: 1), context: match.range)
            hide(NSRange(location: NSMaxRange(match.range) - 1, length: 1), context: match.range)
            if !visible(match.range) {
                storage.addAttribute(.kern, value: 3, range: NSRange(location: match.range.location, length: 1))
                storage.addAttribute(.kern, value: 3, range: NSRange(location: NSMaxRange(match.range) - 1, length: 1))
            }
            inlineCodeRanges.append(match.range)
        }
        inlineCodeIndex = MarkdownRangeIndex(inlineCodeRanges)
        let codeRanges = blockRanges + inlineCodeRanges
        let mathSpans = contains("$") || contains("\\(") || contains("\\[")
            ? MarkdownMath.spans(in: text, excluding: codeRanges) : []
        mathIndex = MarkdownRangeIndex(mathSpans.map(\.range))
        // CommonMark escapes are presentation syntax, not visible backslashes.
        // Consume pairs so a literal escaped backslash cannot escape the next mark.
        var escapes: [NSRange] = []
        var escapeIndex = 0
        while escapeIndex + 1 < source.length {
            let tail = NSRange(location: escapeIndex, length: source.length - escapeIndex - 1)
            let slash = source.range(of: "\\", options: .literal, range: tail)
            guard slash.location != NSNotFound else { break }
            escapeIndex = slash.location
            let pair = NSRange(location: escapeIndex, length: 2)
            if Self.escapedPunctuation.contains(source.character(at: escapeIndex + 1)), !inCode(pair) {
                escapes.append(pair)
                escapeIndex += 2
            } else { escapeIndex += 1 }
        }
        let formatSource = NSMutableString(string: text)
        for span in mathSpans {
            let masked = source.substring(with: span.range).utf16.map { $0 == 10 ? "\n" : " " }.joined()
            formatSource.replaceCharacters(in: span.range, with: masked)
        }
        for range in inlineCodeRanges { formatSource.replaceCharacters(in: range, with: String(repeating: " ", count: range.length)) }
        for escape in escapes { formatSource.replaceCharacters(in: escape, with: "  ") }
        func formatMatches(_ pattern: String) -> [NSTextCheckingResult] {
            Self.lineMatches(pattern, in: formatSource as String, range: full)
        }
        let boldItalic = NSFontManager.shared.convert(.systemFont(ofSize: 16), toHaveTrait: [.boldFontMask, .italicFontMask])
        let formats: [(String, NSAttributedString.Key, Any, Int)] = [
            (#"(?<![\\*])\*\*\*([^*\n]+)\*\*\*(?!\*)"#, .font, boldItalic, 3),
            (#"(?<![\\*])\*\*([^\n]+?)\*\*(?!\*)"#, .font, NSFont.boldSystemFont(ofSize: 16), 2),
            (#"(?<![\\*])\*([^*\n]+)\*(?!\*)"#, .font, NSFontManager.shared.convert(.systemFont(ofSize: 16), toHaveTrait: .italicFontMask), 1),
            (#"(?<![\\\p{L}\p{N}_])___([^_\n]+)___(?![\p{L}\p{N}_])"#, .font, boldItalic, 3),
            (#"(?<![\\\p{L}\p{N}_])__([^\n]+?)__(?![\p{L}\p{N}_])"#, .font, NSFont.boldSystemFont(ofSize: 16), 2),
            (#"(?<![\\\p{L}\p{N}_])_([^_\n]+)_(?![\p{L}\p{N}_])"#, .font, NSFontManager.shared.convert(.systemFont(ofSize: 16), toHaveTrait: .italicFontMask), 1),
            ("(?<!\\\\)~~([^~\\n]+)~~", .strikethroughStyle, NSUnderlineStyle.single.rawValue, 2)
        ]
        for (pattern, key, value, count) in formats {
            for match in formatMatches(pattern) where !inCode(match.range) {
                let body = source.substring(with: match.range(at: 1))
                guard body.first?.isWhitespace == false, body.last?.isWhitespace == false else { continue }
                if key == .font, let requested = value as? NSFont {
                    let traits = NSFontManager.shared.traits(of: requested)
                    var fonts: [(NSRange, NSFont)] = []
                    storage.enumerateAttribute(.font, in: match.range(at: 1)) { value, range, _ in
                        fonts.append((range, NSFontManager.shared.convert(value as? NSFont ?? requested, toHaveTrait: traits)))
                    }
                    for (range, font) in fonts { storage.addAttribute(.font, value: font, range: range) }
                } else { storage.addAttribute(key, value: value, range: match.range(at: 1)) }
                hide(NSRange(location: match.range.location, length: count), context: match.range)
                hide(NSRange(location: NSMaxRange(match.range) - count, length: count), context: match.range)
                // Mask consumed markers so nested emphasis such as `**a *b***` still finds its inner pair.
                let mask = String(repeating: "\u{1}", count: count)
                formatSource.replaceCharacters(in: NSRange(location: match.range.location, length: count), with: mask)
                formatSource.replaceCharacters(in: NSRange(location: NSMaxRange(match.range) - count, length: count), with: mask)
            }
        }
        for span in hasTags ? InlineUnderline.spans(in: text, excluding: codeRanges) : [] {
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: span.content)
            hide(span.opening, context: span.range)
            hide(span.closing, context: span.range)
        }
        for match in matches("(?<!\\\\)\\[([^]\\n]+)\\]\\(([^)\\n]+)\\)") where !inCode(match.range) {
            guard let url = URL(string: source.substring(with: match.range(at: 2))) else { continue }
            storage.addAttributes([.link: url, .foregroundColor: taskAccent], range: match.range(at: 1))
            hide(NSRange(location: match.range.location, length: 1), context: match.range)
            hide(NSRange(location: NSMaxRange(match.range(at: 1)), length: NSMaxRange(match.range) - NSMaxRange(match.range(at: 1))), context: match.range)
        }
        for match in matches("\\[\\[([^]\\n]+)\\]\\]") where !inCode(match.range) {
            let content = source.substring(with: match.range(at: 1))
            let parts = content.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            var url = URLComponents(); url.scheme = "derecho-note"; url.host = "open"
            url.queryItems = [.init(name: "target", value: String(parts[0]))]
            let labelStart = parts.count == 2 ? match.range(at: 1).location + String(parts[0]).utf16.count + 1 : match.range(at: 1).location
            let label = NSRange(location: labelStart, length: NSMaxRange(match.range(at: 1)) - labelStart)
            if let link = url.url { storage.addAttributes([.link: link, .foregroundColor: taskAccent], range: label) }
            hide(NSRange(location: match.range.location, length: labelStart - match.range.location), context: match.range)
            hide(NSRange(location: NSMaxRange(label), length: 2), context: match.range)
        }
        for escape in escapes {
            hide(NSRange(location: escape.location, length: 1), context: escape)
        }
        renderedMath = []
        for span in mathSpans where !visible(span.range) {
            let font = storage.attribute(.font, at: span.range.location, effectiveRange: nil) as? NSFont
            guard let original = MarkdownMathRenderer.render(span, source: text, fontSize: span.display ? (paper ? 14 : 20) : (font?.pointSize ?? bodySize)) else { continue }
            let availableWidth = (textContainer?.containerSize.width ?? 680) - 2 * (textContainer?.lineFragmentPadding ?? 5) - 2
            let render = original.fitting(width: availableWidth)
            renderedMath.append(render)
            storage.addAttribute(.foregroundColor, value: NSColor.clear, range: span.range)
            if span.display {
                let style = NSMutableParagraphStyle(); style.alignment = .center
                style.paragraphSpacingBefore = 10; style.paragraphSpacing = 10
                style.minimumLineHeight = render.size.height + 16
                storage.addAttribute(.paragraphStyle, value: style, range: source.lineRange(for: span.range))
            } else if render.size.height > (font?.ascender ?? 16) - (font?.descender ?? -4) {
                let style = (storage.attribute(.paragraphStyle, at: span.range.location, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                style.minimumLineHeight = max(style.minimumLineHeight, render.size.height + 6)
                storage.addAttribute(.paragraphStyle, value: style, range: source.lineRange(for: span.range))
            }
        }
        for (location, render) in paperHTML {
            let range = NSRange(location: location, length: 1)
            let style = NSMutableParagraphStyle()
            style.minimumLineHeight = render.size.height + 8
            style.maximumLineHeight = style.minimumLineHeight
            storage.addAttributes([.paragraphStyle: style, .foregroundColor: NSColor.clear], range: range)
        }
        renderedImages = MarkdownImageRenderer.render(source: text, directory: imageDirectory, root: imageRoot,
            width: textContainer?.containerSize.width ?? 680, maximumHeight: paperHeight.map { $0 - 24 } ?? 1200)
            .filter { !inCode(NSRange(location: $0.range.location, length: 1)) }
        for image in renderedImages {
            storage.addAttribute(.foregroundColor, value: NSColor.clear, range: image.range)
            let style = NSMutableParagraphStyle(); style.minimumLineHeight = image.size.height + 16; style.paragraphSpacing = 8
            storage.addAttribute(.paragraphStyle, value: style, range: image.range)
        }
        (layoutManager as? FoldingLayoutManager)?.images = Dictionary(uniqueKeysWithValues: renderedImages.map { ($0.range.location, $0) })
        let previousImageViews = imageViews
        var retainedImageViews = Set<ObjectIdentifier>()
        imageViews = renderedImages.map { render in
            let view = previousImageViews.first { !retainedImageViews.contains(ObjectIdentifier($0)) && $0.matches(render, editable: isEditable) } ?? MarkdownImageView()
            retainedImageViews.insert(ObjectIdentifier(view))
            view.editable = isEditable; view.maximumWidth = max(48, (textContainer?.containerSize.width ?? 680) - 16)
            view.configure(render); view.selected = selectedImageLocation == render.range.location
            view.onSelect = { [weak self] in self?.selectImage(at: render.range.location) }
            view.onChange = { [weak self] width, crop in self?.changeImage(at: render.range.location, width: width, crop: crop) }
            view.onDelete = { [weak self] in self?.selectedImageLocation = render.range.location; self?.removeSelectedImage() }
            view.onCopy = { [weak self] in self?.selectedImageLocation = render.range.location; self?.copySelectedImage() }
            if view.superview == nil { addSubview(view) }; return view
        }
        previousImageViews.filter { !retainedImageViews.contains(ObjectIdentifier($0)) }.forEach { $0.removeFromSuperview() }
        (layoutManager as? FoldingLayoutManager)?.math = Dictionary(uniqueKeysWithValues: renderedMath.map { ($0.span.range.location, $0) })
        let previousHTML = Dictionary(uniqueKeysWithValues: renderedHTML.map { ($0.block.id, $0.view) })
        renderedHTML = []
        htmlSupportRanges = showHTML ? htmlDocument?.supportRanges ?? [] : []
        let hiddenHTML = NSMutableParagraphStyle(); hiddenHTML.minimumLineHeight = 0.01; hiddenHTML.maximumLineHeight = 0.01
        if showHTML, let htmlDocument {
            let width = max(80, (textContainer?.containerSize.width ?? frame.width) - 2 * (textContainer?.lineFragmentPadding ?? 5))
            let blocks = htmlDocument.blocks.filter { (try? NotebookCustomUI.validate($0.source)) != nil }
            for block in blocks {
                let view = previousHTML[block.id] ?? MarkdownHTMLView()
                let render = RenderedMarkdownHTML(block: block, view: view, size: NSSize(width: width, height: view.contentHeight))
                renderedHTML.append(render)
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear, .paragraphStyle: hiddenHTML], range: block.range)
                applyHTMLParagraphHeight(render, to: storage, source: source)
                if view.superview == nil { addSubview(view) }
                view.waitsForHostLayout = true
                view.heightChanged = { [weak self, weak view] in
                    if let view { self?.scheduleHTMLLayout(for: view) }
                }
                view.configure(source: htmlDocument.styles + block.source + htmlDocument.scripts,
                    dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, accent: taskAccent,
                    defersInitialLoad: blocks.count > 8)
            }
            for range in htmlSupportRanges {
                storage.addAttributes([.font: NSFont.systemFont(ofSize: 0.01), .foregroundColor: NSColor.clear, .paragraphStyle: hiddenHTML], range: range)
            }
        }
        let retainedHTML = Set(renderedHTML.map { ObjectIdentifier($0.view) })
        for view in previousHTML.values where !retainedHTML.contains(ObjectIdentifier(view)) { view.stop(); view.removeFromSuperview() }
        (layoutManager as? FoldingLayoutManager)?.html = Dictionary(uniqueKeysWithValues: renderedHTML.map { ($0.block.range.location, $0) })
        for range in commentRanges where !visible(range) {
            hide(range, context: range)
            let lines = source.paragraphRange(for: range)
            if source.substring(with: lines).trimmingCharacters(in: .whitespacesAndNewlines) == source.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines) {
                let hidden = NSMutableParagraphStyle()
                hidden.minimumLineHeight = 0.01; hidden.maximumLineHeight = 0.01
                storage.addAttribute(.paragraphStyle, value: hidden, range: range)
            }
        }
        selectionContexts = MarkdownRangeIndex(Array(contexts))
        let lastSyntax = source.rangeOfCharacter(from: Self.markdownPunctuation, options: .backwards)
        if lastSyntax.location == NSNotFound { plainTailStart = 0 }
        else if blockRanges.contains(where: { NSMaxRange($0) == source.length }) { plainTailStart = nil }
        else {
            let remainder = NSRange(location: NSMaxRange(lastSyntax), length: source.length - NSMaxRange(lastSyntax))
            let newline = source.range(of: "\n", options: .literal, range: remainder)
            plainTailStart = newline.location == NSNotFound ? nil : NSMaxRange(newline)
        }
        storage.endEditing()
        var changed: [NSRange] = []
        target.beginEditing()
        storage.enumerateAttributes(in: full) { attributes, range, _ in
            var location = range.location
            while location < NSMaxRange(range) {
                var effective = NSRange()
                let current = target.attributes(at: location, longestEffectiveRange: &effective, in: NSRange(location: location, length: NSMaxRange(range) - location))
                if !(current as NSDictionary).isEqual(to: attributes) {
                    target.setAttributes(attributes, range: effective)
                    changed.append(source.paragraphRange(for: effective))
                }
                location = NSMaxRange(effective)
            }
        }
        target.endEditing()
        if !changed.isEmpty { styleGeneration += 1 }
        documentUndo.enableUndoRegistration()
        (layoutManager as? FoldingLayoutManager)?.foldedRanges = blocks.compactMap {
            collapsedBlocks.contains($0.id) ? foldedRange(for: $0) : nil
        } + renderedTables.compactMap(\.foldedRange) + renderedMath.map(\.foldedRange) + renderedImages.map(\.foldedRange) + renderedHTML.map(\.foldedRange) + htmlSupportRanges
        // Selection callbacks can restyle text during an AppKit character edit.
        // In that path, font changes outside the edited paragraph can retain
        // glyph IDs from the previous font. Regenerate them after styling.
        for range in changed {
            layoutManager?.invalidateGlyphs(forCharacterRange: range, changeInLength: 0, actualCharacterRange: nil)
            layoutManager?.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        }
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        typingAttributes = plainAttributes
        syncVisualTableControls()
        positionHTMLViews()
        scheduleHTMLStartup()
    }

    private func scheduleHTMLStartup(after delay: TimeInterval = 0.016) {
        guard !htmlStartupScheduled, renderedHTML.contains(where: { $0.view.hasPendingLoad }) else { return }
        htmlStartupScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.startHTMLBatch()
        }
    }

    private func startHTMLBatch() {
        htmlStartupScheduled = false
        let viewport = visibleRect
        let pending = renderedHTML.map(\.view).filter(\.hasPendingLoad)
        let visible = pending.filter { viewport.intersects($0.frame) }
        let quietDelay = SidebarScrollActivity.delayRemaining(in: window)
        if visible.isEmpty && quietDelay > 0 {
            scheduleHTMLStartup(after: max(0.016, quietDelay))
            return
        }
        // Creating a WebView can take longer than the batch budget by itself.
        // Leave offscreen work until the sidebar in this window has settled.
        let ordered = quietDelay > 0 ? visible : visible + pending.filter { !viewport.intersects($0.frame) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(12))
        // Every block starts, with visible blocks first and a chance for AppKit
        // to draw or handle input between batches.
        for view in ordered {
            view.startPendingLoad()
            if clock.now >= deadline { break }
        }
        scheduleHTMLStartup()
    }

    private func applyHTMLParagraphHeight(_ render: RenderedMarkdownHTML, to storage: NSTextStorage, source: NSString) {
        let firstLine = source.lineRange(for: NSRange(location: render.block.range.location, length: 0))
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = render.size.height + 12
        style.maximumLineHeight = style.minimumLineHeight
        storage.addAttribute(.paragraphStyle, value: style, range: NSIntersectionRange(firstLine, render.block.range))
    }

    private func scheduleHTMLLayout(for view: MarkdownHTMLView) {
        pendingHTMLHeights.insert(ObjectIdentifier(view))
        guard !updatingHTMLHeights else { return }
        updatingHTMLHeights = true
        DispatchQueue.main.async { [weak self] in self?.applyPendingHTMLLayout() }
    }

    private func applyPendingHTMLLayout() {
        updatingHTMLHeights = false
        let pending = pendingHTMLHeights
        pendingHTMLHeights.removeAll()
        guard let storage = textStorage, let manager = layoutManager as? FoldingLayoutManager else { return }
        // A WebKit measurement changes one paragraph, never the document syntax.
        // Apply the reports together so a note with many embeds reflows once per batch.
        let source = storage.string as NSString
        var changed: [NSRange] = []
        var measured: [MarkdownHTMLView] = []
        storage.beginEditing()
        for index in renderedHTML.indices {
            let existing = renderedHTML[index]
            guard pending.contains(ObjectIdentifier(existing.view)), existing.view.hasMeasuredContent,
                  NSMaxRange(existing.block.range) <= storage.length else { continue }
            measured.append(existing.view)
            let height = existing.view.contentHeight
            guard height != existing.size.height else { continue }
            let updated = RenderedMarkdownHTML(block: existing.block, view: existing.view,
                size: NSSize(width: existing.size.width, height: height))
            renderedHTML[index] = updated
            manager.html[existing.block.range.location] = updated
            applyHTMLParagraphHeight(updated, to: storage, source: source)
            changed.append(NSRange(location: existing.block.range.location, length: 1))
        }
        storage.endEditing()
        if !changed.isEmpty {
            styleGeneration += 1
            for range in changed { manager.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil) }
            positionHTMLViews()
            sizeToFit()
            if let scroll = enclosingScrollView {
                scroll.reflectScrolledClipView(scroll.contentView)
                (scroll as? MarkdownScrollView)?.scheduleSectionRefresh()
            }
        }
        for view in measured { view.revealMeasuredContent() }
    }
    private func positionHTMLViews() {
        guard !renderedHTML.isEmpty, let layoutManager, let textContainer else { return }
        // Folding can move later paragraphs after an HTML anchor has been queried.
        // Finish TextKit's layout before placing native web views over those anchors.
        layoutManager.ensureLayout(for: textContainer)
        for render in renderedHTML {
            let glyph = layoutManager.glyphIndexForCharacter(at: render.block.range.location)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            render.view.frame = NSRect(x: textContainerOrigin.x + line.minX + textContainer.lineFragmentPadding, y: textContainerOrigin.y + line.minY, width: render.size.width, height: render.size.height)
            render.view.layoutSubtreeIfNeeded()
        }
    }
    func updateImageSelection() {
        for (render, view) in zip(renderedImages, imageViews) { view.selected = selectedImageLocation == render.range.location }
    }
    private func positionImageViews() {
        guard let layoutManager, let textContainer else { return }
        for (render, view) in zip(renderedImages, imageViews) {
            if view.isResizing { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: render.range.location, length: 1), actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            view.frame = NSRect(x: textContainerOrigin.x + rect.minX, y: textContainerOrigin.y + rect.minY, width: render.size.width, height: render.size.height)
        }
    }

}
