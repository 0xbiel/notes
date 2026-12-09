import AppKit
import PDFKit
import UniformTypeIdentifiers
import LectureCore

@MainActor enum DocumentOutput {
    static let printableExtensions: Set<String> = ["md", "tex", "pdf", "docx", "rtf", "txt", "png", "jpg", "jpeg", "heic", "gif", "webp", "tiff", "tif"]

    static func canPrint(_ path: String) -> Bool {
        NotebookCustomUI.isCustomUI(path) || printableExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    static func canExportPDF(_ path: String) -> Bool {
        NotebookCustomUI.isCustomUI(path) || ["md", "tex"].contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    private static var contentSize: NSSize {
        let info = printInfo()
        return NSSize(width: info.paperSize.width - info.leftMargin - info.rightMargin,
                      height: info.paperSize.height - info.topMargin - info.bottomMargin)
    }

    static func markdownView(_ source: String, directory: URL, root: URL) -> MarkdownTextView {
        paperView(paperSource(source), directory: directory, root: root, html: [:])
    }

    private static func paperView(_ source: String, directory: URL?, root: URL?, html: [Int: MarkdownPaperHTML]) -> MarkdownTextView {
        let width = contentSize.width, height = contentSize.height
        let view = MarkdownTextView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        view.appearance = NSAppearance(named: .aqua)
        view.paperHeight = height
        view.textContainer?.lineFragmentPadding = 0
        view.liveEditing = false
        // AppKit draws the completed capture synchronously during printing.
        view.rendersEmbeddedHTML = false
        view.isEditable = false
        view.imageDirectory = directory
        view.imageRoot = root
        view.paperHTML = html
        view.string = source
        view.appearance?.performAsCurrentDrawingAppearance { view.renderMarkdown() }
        view.sizeToFit()
        view.paperPages = MarkdownPaperPagination.pages(for: view, width: width, height: height)
        return view
    }

    private static func paperSource(_ source: String) -> String {
        guard source.contains("$$") || source.contains("\\[") else { return source }
        let html = source.contains("<") ? MarkdownHTML.parse(source) : nil
        let excluded = MarkdownComments.ranges(in: source) + (html?.blocks.map(\.range) ?? []) + (html?.supportRanges ?? [])
        let spans = MarkdownMath.spans(in: source, excluding: excluded).filter(\.display)
        let paper = NSMutableString(string: source)
        for span in spans.reversed() {
            let content = paper.substring(with: span.content)
            guard content.rangeOfCharacter(from: .newlines) != nil else { continue }
            // The print layout folds formula glyphs. Keeping the formula on one
            // source line leaves the following paragraph's line breaks intact.
            let lines = content.components(separatedBy: .newlines)
            paper.replaceCharacters(in: span.content, with: lines.joined(separator: " ").trimmingCharacters(in: .whitespaces))
        }
        return paper as String
    }

    static func printInfo() -> NSPrintInfo {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        info.topMargin = 44; info.bottomMargin = 44
        info.leftMargin = 48; info.rightMargin = 48
        info.isHorizontallyCentered = false; info.isVerticallyCentered = false
        info.horizontalPagination = .fit; info.verticalPagination = .automatic
        return info
    }

    static func markdownPDF(_ source: String, directory: URL, root: URL) async throws -> Data {
        let normalized = paperSource(source)
        guard normalized.contains("<") || normalized.localizedCaseInsensitiveContains("html-ui")
                || normalized.localizedCaseInsensitiveContains("notebook-ui") else {
            return try pdf(paperView(normalized, directory: directory, root: root, html: [:]))
        }
        let html = MarkdownHTML.parse(normalized)
        guard !html.blocks.isEmpty else {
            return try pdf(paperView(normalized, directory: directory, root: root, html: [:]))
        }
        let original = normalized as NSString
        let text = NSMutableString(capacity: original.length)
        var captures: [Int: MarkdownPaperHTML] = [:]
        let blocks = Dictionary(uniqueKeysWithValues: html.blocks.map { ($0.range, $0) })
        let ranges = (html.blocks.map(\.range) + html.supportRanges).sorted { $0.location < $1.location }
        var copiedThrough = 0
        for range in ranges {
            text.append(original.substring(with: NSRange(location: copiedThrough, length: range.location - copiedThrough)))
            if let block = blocks[range] {
                if (try? NotebookCustomUI.validate(block.source)) != nil {
                    captures[text.length] = try await MarkdownPaperHTML.render(
                        html.styles + block.source + html.scripts, width: contentSize.width,
                        height: contentSize.height - 12, embedded: true)
                    text.append("\u{FFFC}\n")
                } else {
                    text.append(original.substring(with: range))
                }
            }
            copiedThrough = NSMaxRange(range)
        }
        text.append(original.substring(from: copiedThrough))
        return try pdf(paperView(text as String, directory: directory, root: root, html: captures))
    }

    static func customUIPDF(_ source: String) async throws -> Data {
        let render = try await MarkdownPaperHTML.render(source, width: contentSize.width,
                                                       height: contentSize.height - 12, embedded: false)
        return try pdf(paperView("\u{FFFC}", directory: nil, root: nil, html: [0: render]))
    }

    private static func pdf(_ view: MarkdownTextView) throws -> Data {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let info = printInfo()
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = temporary
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.showsPrintPanel = false; operation.showsProgressPanel = false
        guard operation.run(), let document = PDFDocument(url: temporary), document.pageCount > 0 else {
            throw MediaError.invalid("Unable to generate the rendered PDF.")
        }
        return try Data(contentsOf: temporary)
    }

    static func pdfPrintOperation(_ document: PDFDocument, printInfo info: NSPrintInfo) -> NSPrintOperation {
        info.topMargin = 0
        info.bottomMargin = 0
        info.leftMargin = 0
        info.rightMargin = 0
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.horizontalPagination = .clip
        info.verticalPagination = .clip
        return NSPrintOperation(view: PDFPaperPrintView(document: document, paperSize: info.paperSize), printInfo: info)
    }

    static func printPDF(_ document: PDFDocument) throws {
        guard let firstPage = document.page(at: 0) else { throw MediaError.invalid("Unable to print this PDF.") }
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        let size = PDFPaperPrintView.size(of: firstPage)
        info.orientation = size.width > size.height ? .landscape : .portrait
        let operation = pdfPrintOperation(document, printInfo: info)
        operation.showsPrintPanel = true
        operation.run()
    }

    static func printFile(_ url: URL) throws {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            guard let document = PDFDocument(url: url) else { throw MediaError.invalid("Invalid PDF.") }
            try printPDF(document)
        } else if ["docx", "rtf", "txt"].contains(ext) {
            let options: [NSAttributedString.DocumentReadingOptionKey: Any] = ext == "docx" ? [.documentType: NSAttributedString.DocumentType.officeOpenXML] : ext == "rtf" ? [.documentType: NSAttributedString.DocumentType.rtf] : [.documentType: NSAttributedString.DocumentType.plain]
            let text = try NSAttributedString(url: url, options: options, documentAttributes: nil)
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 515, height: 100))
            view.textStorage?.setAttributedString(text); view.isEditable = false
            view.isVerticallyResizable = true; view.sizeToFit()
            NSPrintOperation(view: view, printInfo: printInfo()).run()
        } else {
            guard printableExtensions.contains(ext), let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
                throw MediaError.invalid("This file cannot be printed.")
            }
            let view = NSImageView(frame: NSRect(x: 0, y: 0, width: 515, height: 770))
            view.image = image; view.imageScaling = .scaleProportionallyUpOrDown
            NSPrintOperation(view: view, printInfo: printInfo()).run()
        }
    }
}

@MainActor extension Workbench {
    var canPrintDocument: Bool {
        selectedLibraryPath.map(DocumentOutput.canPrint) ?? false
    }
    func exportSelectedPDF() {
        guard let path = selectedLibraryPath, let workspace else { return }
        let snapshot = drafts[path]
        let root = workspace.courseRoot.appendingPathComponent(currentNotebook.rootPrefix)
        let panel = NSSavePanel(); panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent + ".pdf"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            Task { @MainActor in
                do {
                    let data: Data
                    if LaTeXDocument.isSource(path) { data = try await self.latexController(path).compile() }
                    else if NotebookCustomUI.isCustomUI(path) {
                        data = try await DocumentOutput.customUIPDF(snapshot ?? workspace.readNote(path))
                    } else if path.hasSuffix(".md") {
                        data = try await DocumentOutput.markdownPDF(snapshot ?? workspace.readNote(path),
                            directory: workspace.fileURL(path).deletingLastPathComponent(), root: root)
                    } else { throw MediaError.invalid("Select the document again before exporting.") }
                    try data.write(to: url, options: .atomic)
                    self.statusText = "PDF: " + url.lastPathComponent
                } catch { self.errorText = error.localizedDescription }
            }
        }
    }
    func printSelectedDocument() {
        guard let path = selectedLibraryPath, let workspace else { return }
        let snapshot = drafts[path]
        let root = workspace.courseRoot.appendingPathComponent(currentNotebook.rootPrefix)
        Task { @MainActor in
            do {
                if LaTeXDocument.isSource(path) {
                    let data = try await latexController(path).compile()
                    guard let document = PDFDocument(data: data) else { throw MediaError.invalid("Invalid compiled PDF.") }
                    try DocumentOutput.printPDF(document)
                } else if NotebookCustomUI.isCustomUI(path) || path.hasSuffix(".md") {
                    let source = try snapshot ?? workspace.readNote(path)
                    let data: Data
                    if NotebookCustomUI.isCustomUI(path) { data = try await DocumentOutput.customUIPDF(source) }
                    else {
                        data = try await DocumentOutput.markdownPDF(source,
                            directory: workspace.fileURL(path).deletingLastPathComponent(), root: root)
                    }
                    guard let document = PDFDocument(data: data) else { throw MediaError.invalid("Invalid rendered PDF.") }
                    try DocumentOutput.printPDF(document)
                } else { try DocumentOutput.printFile(workspace.fileURL(path)) }
            } catch { errorText = error.localizedDescription }
        }
    }
}
