import AppKit
import CoreGraphics
import LectureCore
import WebKit

struct MarkdownPaperHTML {
    let page: CGPDFPage
    let size: NSSize

    func draw(in rect: NSRect, context: CGContext) {
        let source = page.getBoxRect(.mediaBox)
        context.saveGState()
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: rect.width / source.width, y: -rect.height / source.height)
        context.translateBy(x: -source.minX, y: -source.minY)
        context.drawPDFPage(page)
        context.restoreGState()
    }

    @MainActor static func render(_ source: String, width: CGFloat, height: CGFloat, embedded: Bool) async throws -> Self {
        try NotebookCustomUI.validate(source)
        let view = MarkdownHTMLView()
        defer { view.stop() }
        // Use a regular reading width and fit the rendered result to the paper.
        // This preserves the proportions of the UI and gives its text room to wrap.
        let surfaceWidth = max(width, 660)
        let surfaceHeight = ceil(height * surfaceWidth / width)
        view.frame = NSRect(x: 0, y: 0, width: surfaceWidth, height: surfaceHeight)
        view.configure(source: source, dark: false, accent: .controlAccentColor, paper: true, embedded: embedded)
        let deadline = ContinuousClock.now + .seconds(10)
        try await wait(until: deadline) { view.hasMeasuredContent && !view.webView.isLoading }
        view.webView.frame.size.height = max(surfaceHeight, view.contentHeight)

        let configuration = WKPDFConfiguration()
        configuration.rect = NSRect(x: 0, y: 0, width: surfaceWidth, height: view.contentHeight)
        var result: Result<Data, Error>?
        view.webView.createPDF(configuration: configuration) { result = $0 }
        try await wait(until: deadline) { result != nil }
        guard let data = try result?.get(), let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              let page = document.page(at: 1) else {
            throw MediaError.invalid("Unable to capture the custom UI for print.")
        }
        let bounds = page.getBoxRect(.mediaBox)
        guard bounds.width > 0, bounds.height > 0 else {
            throw MediaError.invalid("The custom UI has no printable content.")
        }
        let scale = min(width / bounds.width, height / bounds.height)
        return Self(page: page, size: NSSize(width: bounds.width * scale, height: bounds.height * scale))
    }

    @MainActor private static func wait(until deadline: ContinuousClock.Instant, for ready: () -> Bool) async throws {
        while !ready() {
            guard ContinuousClock.now < deadline else {
                throw MediaError.invalid("The custom UI took too long to render for print.")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
    }
}
