import XCTest
import AppKit
import WebKit
@testable import Notes

final class MarkdownHTMLViewTests: XCTestCase {
    private final class CountingRootView: NSView {
        private(set) var hitTests = 0
        override func hitTest(_ point: NSPoint) -> NSView? {
            hitTests += 1
            return super.hitTest(point)
        }
    }

    @MainActor func testScrollingOverTallHTMLMovesTheNoteAndRespectsOverlays() async throws {
        _ = NSApplication.shared
        let source = String(repeating: "A paragraph before the interactive entry.\n\n", count: 12) + """
        <section style="height:1000px">
        <details><summary>Check this entry</summary><p>Debit and credit agree.</p></details>
        </section>

        """ + String(repeating: "A paragraph after the interactive entry.\n\n", count: 40)
        let viewport = NSRect(x: 0, y: 0, width: 700, height: 360)
        let view = MarkdownTextView(frame: viewport)
        let sidebarWidth: CGFloat = 160
        let scroll = MarkdownScrollView(frame: viewport.offsetBy(dx: sidebarWidth, dy: 0))
        scroll.hasVerticalScroller = true; scroll.documentView = view
        let frame = NSRect(x: 0, y: 0, width: viewport.width + sidebarWidth, height: viewport.height)
        let root = CountingRootView(frame: frame)
        root.addSubview(NSScrollView(frame: NSRect(x: 0, y: 0, width: sidebarWidth, height: viewport.height)))
        root.addSubview(scroll)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        window.setFrameOrigin(NSPoint(x: -6000, y: -6000)); window.orderFrontRegardless()
        defer { view.renderedHTML.forEach { $0.view.stop() }; window.close() }
        view.string = source; view.liveEditing = false; view.isEditable = false
        view.renderMarkdown(); view.layoutManager?.ensureLayout(for: view.textContainer!); view.sizeToFit()
        let embedded = try XCTUnwrap(view.renderedHTML.first?.view)
        try await waitFor { embedded.hasMeasuredContent && !embedded.isHidden && !embedded.webView.isLoading }
        XCTAssertGreaterThan(embedded.contentHeight, scroll.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: embedded.frame.minY + 80))
        scroll.reflectScrolledClipView(scroll.contentView)
        func wheel(_ delta: Int32) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0))
            return try XCTUnwrap(NSEvent(cgEvent: cg))
        }
        let sidebarPoint = root.convert(NSPoint(x: sidebarWidth / 2, y: viewport.height / 2), to: nil)
        let initialHitTests = root.hitTests
        XCTAssertFalse(MarkdownHTMLWheelRouter.forward(try wheel(-100), at: sidebarPoint, in: window))
        XCTAssertEqual(root.hitTests, initialHitTests, "Sidebar wheel events must skip the document hit test")

        let point = embedded.convert(NSPoint(x: 150, y: 160), to: nil)
        let hit = try XCTUnwrap(root.hitTest(point))
        XCTAssertTrue(hit === embedded.webView || hit.isDescendant(of: embedded.webView))
        let before = scroll.contentView.bounds.minY
        XCTAssertTrue(MarkdownHTMLWheelRouter.forward(try wheel(-100), at: point, in: window))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, before, "Scrolling while only HTML is visible must move the note")
        let down = scroll.contentView.bounds.minY
        let nextPoint = embedded.convert(NSPoint(x: 150, y: 260), to: nil)
        XCTAssertTrue(MarkdownHTMLWheelRouter.forward(try wheel(60), at: nextPoint, in: window))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(scroll.contentView.bounds.minY, down)
        let overlay = NSButton(frame: NSRect(x: point.x - 10, y: point.y - 10, width: 100, height: 40))
        root.addSubview(overlay, positioned: .above, relativeTo: nil)
        let underOverlay = scroll.contentView.bounds.minY
        XCTAssertFalse(MarkdownHTMLWheelRouter.forward(try wheel(-100), at: point, in: window))
        XCTAssertEqual(scroll.contentView.bounds.minY, underOverlay, "A shared composer or other overlay must retain its own scrolling")
        overlay.removeFromSuperview()

        scroll.alphaValue = 0
        let hitTestsBeforeHiddenPane = root.hitTests
        XCTAssertFalse(MarkdownHTMLWheelRouter.forward(try wheel(-100), at: point, in: window))
        XCTAssertEqual(root.hitTests, hitTestsBeforeHiddenPane, "A hidden pane is not a wheel target")
        scroll.alphaValue = 1

        XCTAssertFalse(embedded.forwardScrollEvent(try wheel(-100), at: NSPoint(x: -20, y: -20), in: window))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        XCTAssertFalse(embedded.forwardScrollEvent(click, at: point, in: window), "HTML clicks must still reach WebKit")
    }

    @MainActor func testFirstHTMLMeasurementUnhidesEvenWhenHeightIsUnchanged() async throws {
        _ = NSApplication.shared
        let view = MarkdownHTMLView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { view.stop(); window.close() }
        var measurements = 0
        view.heightChanged = { measurements += 1 }
        view.configure(source: "<div></div>", dark: false, accent: .systemBlue)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.isHidden)
        try await waitFor { view.hasMeasuredContent }
        XCTAssertEqual(view.contentHeight, 24)
        XCTAssertFalse(view.isHidden)
        XCTAssertGreaterThanOrEqual(measurements, 1)
    }

    @MainActor func testManyEmbeddedBlocksFinishLayingOutBeyondTheViewport() async throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 720, height: 380)
        let view = MarkdownTextView(frame: frame)
        let scroll = MarkdownScrollView(frame: frame)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        scroll.documentView = view
        defer { view.renderedHTML.forEach { $0.view.stop() }; window.close() }

        let source = "# Preview\n\n" + (1...12).map { index in
            "<section style=\"height:150px\"><p>Invented entry \(index)</p></section>"
        }.joined(separator: "\n\n") + "\n\nThe end."
        view.string = source
        view.liveEditing = false
        view.isEditable = false
        view.renderMarkdown()
        XCTAssertEqual(view.renderedHTML.count, 12)
        XCTAssertTrue(view.renderedHTML.allSatisfy { $0.view.isHidden })

        try await waitFor { view.renderedHTML.allSatisfy { $0.view.hasMeasuredContent && !$0.view.isHidden } }
        XCTAssertEqual(view.string, source)
        var previousBottom = CGFloat.zero
        for render in view.renderedHTML {
            XCTAssertGreaterThanOrEqual(render.view.frame.minY + 1, previousBottom)
            XCTAssertGreaterThan(render.view.frame.height, 120)
            previousBottom = render.view.frame.maxY
        }
        XCTAssertGreaterThan(previousBottom, scroll.contentView.bounds.maxY, "Offscreen embeds must also finish")
    }

    @MainActor func testOpeningPreviewPreservesSpacingAfterLeadingHTMLSupport() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 900, height: 650)
        let scroll = MarkdownScrollView(frame: frame)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        defer { window.close() }

        let style = String(repeating: ".example {}\n", count: 22)
        let source = "<!-- Hidden -->\n<style>\n" + style
            + "</style>\n\nFirst visible Markdown line.\n\n<section><p>Embedded</p></section>\n\n# Final heading.\n"
        let coordinator = LiveMarkdownEditor.Coordinator()
        coordinator.update(LiveMarkdownEditor(documentID: "preview", text: source, editing: false,
            onChange: { _ in }, onLink: { _ in }), scroll: scroll)
        scroll.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(coordinator.editors["preview"])
        defer { editor.renderedHTML.forEach { $0.view.stop() } }
        let layout = try XCTUnwrap(editor.layoutManager)
        let container = try XCTUnwrap(editor.textContainer)
        layout.ensureLayout(for: container)
        let separator = (source as NSString).range(of: "</style>\n\n")
        let glyph = layout.glyphIndexForCharacter(at: NSMaxRange(separator) - 1)
        XCTAssertLessThan(layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).height, 1)
        XCTAssertEqual(editor.string, source)
    }

    @MainActor func testHTMLBlocksReserveSpaceBeforeInteractionAndAfterPaneResize() async throws {
        _ = NSApplication.shared
        let source: String
        if let path = ProcessInfo.processInfo.environment["NOTES_HTML_LAYOUT_SOURCE"] {
            source = try String(contentsOfFile: path, encoding: .utf8)
        } else {
            source = """
            <style>
            .entry { display:grid; grid-template-columns:1fr 1fr; gap:20px; }
            .entry p { min-width:0; } details div { height:190px; }
            </style>

            # Study guide

            A paragraph before the embedded accounting entry.

            <div>
            <section class="entry"><p>Debit: a long account name that wraps in a narrow pane.</p><p>Credit: an equally long account name that wraps on the other side.</p></section>
            <details><summary>Check the entry</summary><div>Additional explanation.</div></details>
            </div>

            The following paragraph must remain below the entry and wrap to the pane width.

            <div><section class="entry"><p>Another debit.</p><p>Another credit.</p></section></div>

            A final paragraph after the second entry.
            """
        }
        let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 1100, height: 700))
        let scroll = MarkdownScrollView(frame: view.frame); scroll.documentView = view
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { window.close() }
        view.string = source; view.liveEditing = false; view.isEditable = false
        view.renderMarkdown()
        func checkLayout(file: StaticString = #filePath, line: UInt = #line) {
            let manager = view.layoutManager!, container = view.textContainer!, text = source as NSString
            manager.ensureLayout(for: container)
            for render in view.renderedHTML where !render.view.isHidden {
                let glyph = manager.glyphIndexForCharacter(at: render.block.range.location)
                XCTAssertTrue(manager.propertyForGlyph(at: glyph).contains(.controlCharacter), file: file, line: line)
                XCTAssertFalse(manager.propertyForGlyph(at: glyph).contains(.null), file: file, line: line)
                let end = NSMaxRange(render.block.range)
                let tail = text.substring(from: end) as NSString
                let following = tail.rangeOfCharacter(from: .whitespacesAndNewlines.inverted)
                guard following.location != NSNotFound else { continue }
                let followingGlyph = manager.glyphIndexForCharacter(at: end + following.location)
                let nextY = manager.lineFragmentRect(forGlyphAt: followingGlyph, effectiveRange: nil).minY + view.textContainerOrigin.y
                XCTAssertGreaterThanOrEqual(nextY + 1, render.view.frame.maxY, "Following text overlaps embedded HTML", file: file, line: line)
            }
        }
        XCTAssertTrue(view.renderedHTML.allSatisfy { $0.view.isHidden && !$0.view.hasMeasuredContent })
        checkLayout()
        for width: CGFloat in [540, 900, 420, 780] {
            scroll.setFrameSize(NSSize(width: width, height: 700))
            view.setFrameSize(NSSize(width: width, height: view.frame.height))
            view.renderMarkdown()
            checkLayout()
            try await Task.sleep(for: .milliseconds(180))
            checkLayout()
        }
        try await waitFor { view.renderedHTML.allSatisfy { !$0.view.webView.isLoading && $0.view.hasMeasuredContent } }
        checkLayout()
        XCTAssertEqual(view.string, source)
    }

    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<160 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Embedded Markdown HTML did not finish laying out")
    }
    @MainActor func testHTMLInMarkdownRendersResizesAndPreservesEditableSource() async throws {
        _ = NSApplication.shared
        let source = """
        # Reclassification at N+3

        One year remains until payment.

        <style>
        .asiento-ui { border:1px solid var(--notebook-border); padding:16px; border-radius:var(--notebook-radius); }
        .as-titulo { font-weight:600; } details div { height:220px; }
        </style>

        <section class="asiento-ui" aria-label="Accounting entry">
        <p class="as-titulo">Reclasificación al cierre de N+3</p>
        <table><tr><td>Debe</td><td>Haber</td></tr><tr><td>(143) 42.857,14 €</td><td>(5293) 42.857,14 €</td></tr></table>
        <details><summary>Asiento cuadrado · Ver comprobación</summary><div>Debe = Haber; diferencia 0,00 €.</div></details>
        <script>window.addEventListener('message', e => { if(e.data === 'expand') document.querySelector('details').open=true; });</script>
        </section>

        ## After the entry

        **No expense is generated** and the total debt is unchanged.
        """
        let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 820, height: 700))
        let scroll = MarkdownScrollView(frame: view.frame)
        scroll.documentView = view
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = scroll
        defer { window.close() }
        view.string = source; view.liveEditing = false; view.isEditable = false
        view.renderMarkdown(); view.layoutManager?.ensureLayout(for: view.textContainer!); view.sizeToFit()
        XCTAssertEqual(view.renderedHTML.count, 1)
        XCTAssertTrue(view.renderedTables.isEmpty, "Tables inside HTML belong to the web frame")
        let embedded = try XCTUnwrap(view.renderedHTML.first?.view)
        try await waitFor { !embedded.webView.isLoading && embedded.hasMeasuredContent }
        XCTAssertEqual(view.string, source)
        XCTAssertGreaterThan(embedded.frame.width, 500)
        XCTAssertGreaterThan(embedded.frame.minY, 50)
        func followingHeadingY() -> CGFloat {
            let location = (source as NSString).range(of: "## After the entry").location
            let manager = view.layoutManager!
            manager.ensureLayout(for: view.textContainer!)
            let glyph = manager.glyphIndexForCharacter(at: location)
            return manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + view.textContainerOrigin.y
        }
        XCTAssertGreaterThanOrEqual(followingHeadingY(), embedded.frame.maxY)
        let originalHeight = embedded.contentHeight
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            embedded.webView.evaluateJavaScript("document.querySelector('iframe').contentWindow.postMessage('expand', '*')") { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        try await waitFor { embedded.contentHeight > originalHeight + 150 }
        XCTAssertGreaterThanOrEqual(followingHeadingY(), embedded.frame.maxY)
        view.appearance = NSAppearance(named: .darkAqua); view.renderMarkdown()
        XCTAssertTrue(view.renderedHTML.first?.view === embedded)
        view.setFrameSize(NSSize(width: 600, height: view.frame.height))
        XCTAssertTrue(view.renderedHTML.first?.view === embedded)
        XCTAssertLessThan(embedded.frame.width, 600)
        view.liveEditing = true; view.isEditable = true; view.renderMarkdown()
        XCTAssertTrue(view.renderedHTML.isEmpty); XCTAssertNil(embedded.superview)
        XCTAssertEqual(view.string, source)
        XCTAssertFalse(view.undoManager?.canUndo ?? true, "Rendering never changes the source or undo history")
    }
    @MainActor func testOrdinaryHTMLCodeFenceDoesNotExecuteAndNativeTableStillRenders() {
        let source = "```html\n<section>Code only</section>\n```\n\n| Native | Table |\n| --- | --- |\n| A | B |\n"
        let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        view.string = source; view.liveEditing = false; view.renderMarkdown()
        XCTAssertTrue(view.renderedHTML.isEmpty)
        XCTAssertEqual(view.renderedTables.count, 1)
        XCTAssertEqual(view.string, source)
    }
}
