import AppKit
import PDFKit

/// AppKit supplies the sheet and the active printer. Fit each PDF crop box
/// inside that sheet as a unit so PDFKit's print scaling cannot shift or clip it.
@MainActor final class PDFPaperPrintView: NSView {
    private let document: PDFDocument

    init(document: PDFDocument, paperSize: NSSize) {
        self.document = document
        super.init(frame: NSRect(origin: .zero, size: paperSize))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func size(of page: PDFPage) -> NSSize {
        let box = page.bounds(for: .cropBox)
        return box.applying(page.transform(for: .cropBox)).size
    }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: document.pageCount)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        // The operation's print info has the user's current printer, paper and orientation.
        NSRect(origin: .zero, size: NSPrintOperation.current?.printInfo.paperSize ?? bounds.size)
    }

    override func locationOfPrintRect(_ rect: NSRect) -> NSPoint {
        // The view coordinates already include the hardware margins.
        .zero
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let operation = NSPrintOperation.current,
              operation.currentPage > 0,
              let page = document.page(at: operation.currentPage - 1),
              let context = NSGraphicsContext.current?.cgContext else { return }
        let sheet = rectForPage(operation.currentPage)
        let imageable = operation.printInfo.imageablePageBounds.intersection(sheet)
        let horizontalMargin = max(imageable.minX, sheet.maxX - imageable.maxX)
        let verticalMargin = max(imageable.minY, sheet.maxY - imageable.maxY)
        let centered = sheet.insetBy(dx: horizontalMargin, dy: verticalMargin)
        let destination = imageable.isEmpty ? sheet : (centered.isEmpty ? imageable : centered)
        let size = Self.size(of: page)
        guard size.width > 0, size.height > 0 else { return }
        let uprightScale = min(destination.width / size.width, destination.height / size.height)
        let rotatedScale = min(destination.width / size.height, destination.height / size.width)
        let rotates = rotatedScale > uprightScale
        let scale = max(uprightScale, rotatedScale)
        context.saveGState()
        context.clip(to: destination)
        context.translateBy(x: destination.midX, y: destination.midY)
        context.scaleBy(x: scale, y: scale)
        if rotates { context.rotate(by: .pi / 2) }
        context.translateBy(x: -size.width / 2, y: -size.height / 2)
        page.draw(with: .cropBox, to: context)
        context.restoreGState()
    }
}
