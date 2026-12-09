import XCTest
import AppKit
import PDFKit
import LectureCore
@testable import Notes

final class DocumentOutputTests: XCTestCase {
    private func environment() throws -> (SafeWorkspace, URL) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".test-workspaces/DocumentOutput-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("copied-course"), withIntermediateDirectories: true)
        return (try SafeWorkspace(root: root, originalRoot: root.appendingPathComponent("original")), root)
    }
    @MainActor func testManyLaTeXOutputsAreNotCapped() async throws {
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let notebook = Notebook.copiedCourse
        let store = try NotebookProjectStore(workspace: workspace, notebooks: [notebook])
        let source = LaTeXDocument.template + String(repeating: " ", count: 1_000_001)
        let outputs = (1...11).map { NotebookDocumentOutput(path: "output/draft-\($0).tex", format: "latex", source: source) }
        let prepared = try await NotebookDocumentOutputWriter.prepare(outputs, documents: [:], changes: [], store: store, notebook: notebook)
        XCTAssertEqual(prepared.count, 11)
        try NotebookDocumentOutputWriter.publish(prepared, workspace: workspace)
        for output in outputs { XCTAssertEqual(try workspace.readFile(output.path), Data(source.utf8)) }
    }
    @MainActor func testMarkdownExportUsesNativeRenderingAndPagination() async throws {
        _ = NSApplication.shared
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "# Homework\n\nInline $x^2$ and **bold**.\n\n| Name | Value |\n| --- | --- |\n| Result | $\\frac{1}{2}$ |\n\n" + (1...80).map { "Paragraph \($0): a complete sentence for pagination.\n\n" }.joined()
        let view = DocumentOutput.markdownView(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        XCTAssertEqual(view.string, source)
        XCTAssertFalse(view.renderedMath.isEmpty)
        XCTAssertEqual(view.renderedTables.count, 1)
        let data = try await DocumentOutput.markdownPDF(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        if let evidence = ProcessInfo.processInfo.environment["NOTES_PDF_EVIDENCE"] { try data.write(to: URL(fileURLWithPath: evidence), options: .atomic) }
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertGreaterThan(pdf.pageCount, 1)
        XCTAssertTrue(pdf.string?.contains("Paragraph 80") == true)
        XCTAssertTrue(pdf.string?.contains("Homework") == true)
        XCTAssertEqual(try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox).height, 841.89, accuracy: 1)
    }
    @MainActor func testPaperTypographyAndTablesAcrossPageBreaks() async throws {
        _ = NSApplication.shared
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let small = "| SmallHeader | Value |\n| --- | --- |\n| SmallFirst | One |\n| SmallLast | Two |\n\n"
        let long = "| Entry | Description |\n| --- | --- |\n"
            + (1...72).map { "| Item\(String(format: "%03d", $0))Begin | Item\(String(format: "%03d", $0))End |\n" }.joined()
        let source = "# Study guide\n\n" + (1...43).map { "Preparation paragraph \($0).\n\n" }.joined()
            + "## Comparison table\n\n" + small + "## Extended table\n\n" + long + "\nFinal note.\n"
        let view = DocumentOutput.markdownView(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        let normal = (source as NSString).range(of: "Preparation paragraph 1").location
        let font = try XCTUnwrap(view.textStorage?.attribute(.font, at: normal, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.pointSize, 11)
        let data = try await DocumentOutput.markdownPDF(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        if let evidence = ProcessInfo.processInfo.environment["NOTES_TABLE_PDF_EVIDENCE"] {
            try data.write(to: URL(fileURLWithPath: evidence), options: .atomic)
        }
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        let pages = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }
        let smallPage = try XCTUnwrap(pages.first { $0.contains("SmallHeader") })
        XCTAssertTrue(smallPage.contains("SmallFirst") && smallPage.contains("SmallLast"))
        XCTAssertTrue(smallPage.contains("Comparison table"))
        let tablePages = pages.filter { $0.contains("Item") }
        XCTAssertGreaterThan(tablePages.count, 1)
        XCTAssertTrue(tablePages.first?.contains("Extended table") == true)
        for row in 1...72 {
            let marker = "Item" + String(format: "%03d", row)
            let rowPages = pages.filter { $0.contains(marker + "Begin") }
            XCTAssertEqual(rowPages.count, 1, marker)
            XCTAssertTrue(rowPages.first?.contains(marker + "End") == true, marker)
        }
        XCTAssertTrue(pages.last?.contains("Final note.") == true)
    }
    @MainActor func testDisplayFormulaKeepsFollowingTextTogether() async throws {
        _ = NSApplication.shared
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = #"""
        Before the formula.

        $$
        \text{Deterioro}=\text{valor en libros}-\text{VA de los flujos futuros que se espera recuperar}
        $$

        **Descontar un cobro futuro** es convertirlo en una cantidad equivalente.
        """#
        let view = DocumentOutput.markdownView(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        XCTAssertEqual(view.renderedMath.count, 1)
        let data = try await DocumentOutput.markdownPDF(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertTrue(pdf.string?.contains("Descontar un cobro futuro") == true)
    }
    @MainActor func testCustomUIExportsRenderedCardsAndPreservesFollowingMarkdown() async throws {
        _ = NSApplication.shared
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = #"""
        <style>.card { background: #e9efff; border: 2px solid #324a89 }</style>

        # Custom UI

        ```html-ui
        <section class="card">
          <h2>Rendered calculator</h2>
          <div id="total"></div>
          <button class="primary">Recalculate</button>
          <svg width="170" height="38"><rect width="160" height="24" rx="8" fill="#315dba"/></svg>
          <script>document.getElementById("total").textContent = ["Total", "42"].join(" ")</script>
        </section>
        ```
        The paragraph after the calculator survives.

        <section style="min-height: 1000px; display: flex; flex-direction: column; justify-content: space-between">
          <p>Start of the tall custom card</p>
          <p>End of the tall custom card</p>
        </section>

        | Native | Table |
        | --- | --- |
        | Value | 15 |

        ```html
        <p>Literal HTML example</p>
        ```
        """#
        let data = try await DocumentOutput.markdownPDF(source, directory: workspace.courseRoot, root: workspace.courseRoot)
        if let evidence = ProcessInfo.processInfo.environment["NOTES_CUSTOM_UI_PDF_EVIDENCE"] {
            try data.write(to: URL(fileURLWithPath: evidence), options: .atomic)
        }
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        let pages = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }
        let cardIndex = try XCTUnwrap(pages.firstIndex { $0.contains("Rendered calculator") })
        let cardPage = pages[cardIndex]
        XCTAssertTrue(cardPage.contains("Total 42"))
        XCTAssertTrue(cardPage.contains("Recalculate"))
        let following = "The paragraph after the calculator survives."
        XCTAssertTrue(cardPage.contains(following))
        let page = try XCTUnwrap(pdf.page(at: cardIndex))
        let selection = try XCTUnwrap(page.selection(for: (cardPage as NSString).range(of: following)))
        let textBounds = selection.bounds(for: page)
        let paper = page.bounds(for: .mediaBox)
        let image = page.thumbnail(of: paper.size, for: .mediaBox)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let scaleX = CGFloat(bitmap.pixelsWide) / paper.width
        let scaleY = CGFloat(bitmap.pixelsHigh) / paper.height
        let xs = Int(textBounds.minX * scaleX)..<Int(ceil(textBounds.maxX * scaleX))
        let ys = Int((paper.height - textBounds.maxY) * scaleY)..<Int(ceil((paper.height - textBounds.minY) * scaleY))
        let visible = ys.contains { y in
            xs.contains { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return max(color.redComponent, color.greenComponent, color.blueComponent) < 0.40
            }
        }
        XCTAssertTrue(visible, "The web capture must leave the next Markdown paragraph visible.")
        let tallPage = try XCTUnwrap(pages.first { $0.contains("Start of the tall custom card") })
        XCTAssertTrue(tallPage.contains("End of the tall custom card"))
        XCTAssertEqual(pages.filter { $0.contains("Start of the tall custom card") }.count, 1)
        let allText = try XCTUnwrap(pdf.string)
        XCTAssertTrue(allText.contains("<p>Literal HTML example</p>"))
        XCTAssertFalse(allText.contains("document.getElementById"))
        XCTAssertFalse(allText.contains("<style>"))

        let standalone = try await DocumentOutput.customUIPDF("<section><h1>Standalone notebook UI</h1><input value='12'></section>")
        let standalonePDF = try XCTUnwrap(PDFDocument(data: standalone))
        XCTAssertTrue(standalonePDF.string?.contains("Standalone notebook UI") == true)
        XCTAssertTrue(DocumentOutput.canPrint("Practice.ui.html"))
        XCTAssertTrue(DocumentOutput.canExportPDF("Practice.ui.html"))
    }

    @MainActor func testExistingPDFPrintsCenteredAndFillsTheSheet() throws {
        _ = NSApplication.shared
        let (_, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("source.pdf")
        var box = CGRect(x: 0, y: 0, width: 252, height: 360)
        let original = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &box, nil))
        original.beginPDFPage(nil)
        original.setFillColor(red: 0.06, green: 0.32, blue: 0.85, alpha: 1)
        original.fill(box.insetBy(dx: 8, dy: 8))
        original.endPDFPage()
        original.closePDF()
        let doc = try XCTUnwrap(PDFDocument(url: input))
        let rotated = try XCTUnwrap(doc.page(at: 0)?.copy() as? PDFPage)
        rotated.rotation = 90
        rotated.setBounds(NSRect(x: 12, y: 20, width: 224, height: 310), for: .cropBox)
        doc.insert(rotated, at: 1)

        let info = NSPrintInfo()
        info.paperSize = CGSize(width: 612, height: 792)
        info.jobDisposition = .save
        let output = root.appendingPathComponent("printed.pdf")
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output
        let operation = DocumentOutput.pdfPrintOperation(doc, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        XCTAssertTrue(operation.run())
        let pdf = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(pdf.pageCount, 2)
        for index in 0..<pdf.pageCount {
            let page = try XCTUnwrap(pdf.page(at: index))
            let size = page.bounds(for: .mediaBox).size
            let image = page.thumbnail(of: NSSize(width: size.width / 4, height: size.height / 4), for: .mediaBox)
            let data = try XCTUnwrap(image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                          color.redComponent < 0.35, color.blueComponent > 0.60 else { continue }
                    minX = min(minX, x)
                    minY = min(minY, y)
                    maxX = max(maxX, x)
                    maxY = max(maxY, y)
                }
            }
            XCTAssertGreaterThan(maxX - minX, bitmap.pixelsWide * 2 / 3)
            XCTAssertGreaterThan(maxY - minY, bitmap.pixelsHigh * 2 / 3)
            XCTAssertEqual(Double(minX + maxX), Double(bitmap.pixelsWide - 1), accuracy: 2)
            XCTAssertEqual(Double(minY + maxY), Double(bitmap.pixelsHigh - 1), accuracy: 2)
        }
    }

    @MainActor func testOutputsAreNotebookScopedAndNeverOverwrite() async throws {
        _ = NSApplication.shared
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        try workspace.createNote("Source.md", text: "# Original\n")
        let store = try NotebookProjectStore(workspace: workspace, notebooks: [.copiedCourse])
        let notebook = Notebook.copiedCourse
        let output = NotebookDocumentOutput(path: "output/homework.tex", format: "latex", source: LaTeXDocument.template)
        let prepared = try await NotebookDocumentOutputWriter.prepare([output], documents: [:], changes: [], store: store, notebook: notebook)
        try NotebookDocumentOutputWriter.publish(prepared, workspace: workspace)
        XCTAssertEqual(try workspace.readFile(output.path), Data(LaTeXDocument.template.utf8))
        await assertDocumentOutputThrows { _ = try await NotebookDocumentOutputWriter.prepare([output], documents: [:], changes: [], store: store, notebook: notebook) }
        await assertDocumentOutputThrows { _ = try await NotebookDocumentOutputWriter.prepare([.init(path: "../escape.tex", format: "latex", source: "bad")], documents: [:], changes: [], store: store, notebook: notebook) }
        await assertDocumentOutputThrows { _ = try await NotebookDocumentOutputWriter.prepare([.init(path: "output/unread.pdf", sourcePath: "Source.md", format: "pdf")], documents: [:], changes: [], store: store, notebook: notebook) }
        await assertDocumentOutputThrows { _ = try await NotebookDocumentOutputWriter.prepare([.init(path: "output/stale.pdf", sourcePath: "Source.md", format: "pdf")], documents: ["Source.md": "stale"], changes: [], store: store, notebook: notebook) }
    }
    @MainActor func testLaTeXDraftSurvivesReloadAndDetectsExternalChanges() throws {
        let (workspace, root) = try environment()
        defer { try? FileManager.default.removeItem(at: root) }
        try workspace.createAsset("Homework.tex", data: Data(LaTeXDocument.template.utf8))
        let controller = LaTeXEditorController(workspace: workspace, path: "Homework.tex")
        controller.change(LaTeXDocument.template + "\n% edited")
        let restored = LaTeXEditorController(workspace: workspace, path: "Homework.tex")
        XCTAssertEqual(restored.source, controller.source); XCTAssertTrue(restored.dirty)
        try restored.save(); XCTAssertFalse(restored.dirty)
        restored.change("my draft")
        try "external change".write(to: workspace.fileURL("Homework.tex"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try restored.save())
        XCTAssertEqual(restored.source, "my draft")
    }
    @MainActor func testLaTeXTemplateCompilesWithLocalTectonic() async throws {
        guard ProcessInfo.processInfo.environment["NOTES_TEST_LATEX"] == "1" else { throw XCTSkip("Opt in with NOTES_TEST_LATEX=1 to exercise the real local compiler.") }
        let data = try await LaTeXDocument.compile(LaTeXDocument.template)
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(pdf.pageCount, 1)
        XCTAssertTrue(pdf.string?.contains("Homework") == true)
    }
}

@MainActor func assertDocumentOutputThrows(
    file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void
) async {
    do {
        try await operation()
        XCTFail("Expected document output preparation to fail", file: file, line: line)
    } catch {}
}
