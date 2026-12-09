import AppKit

@MainActor enum MarkdownPaperPagination {
    static func pages(for view: MarkdownTextView, width: CGFloat, height: CGFloat) -> [NSRect] {
        guard let layout = view.layoutManager, let container = view.textContainer else {
            return [NSRect(x: 0, y: 0, width: width, height: height)]
        }
        layout.ensureLayout(for: container)
        let origin = view.textContainerOrigin.y
        var edges: [CGFloat] = []
        var keepTogether: [ClosedRange<CGFloat>] = []
        let text = view.string as NSString
        var paragraphs: [Int: [NSRect]] = [:]
        let usedHeight = max(1, ceil(layout.usedRect(for: container).maxY + origin))
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { rect, _, _, glyphs, _ in
            let line = rect.offsetBy(dx: 0, dy: origin)
            edges.append(line.minY)
            edges.append(line.maxY)
            guard glyphs.length > 0 else { return }
            let start = layout.characterIndexForGlyph(at: glyphs.location)
            guard start < text.length else { return }
            let paragraph = text.paragraphRange(for: NSRange(location: start, length: 0))
            paragraphs[paragraph.location, default: []].append(line)
        }
        for lines in paragraphs.values where lines.count > 1 {
            func keepLines(_ first: NSRect, _ last: NSRect) {
                if last.maxY - first.minY <= height { keepTogether.append(first.minY...last.maxY) }
            }
            if lines.count < 4 {
                keepLines(lines[0], lines[lines.count - 1])
            } else {
                keepLines(lines[0], lines[1])
                keepLines(lines[lines.count - 2], lines[lines.count - 1])
            }
        }
        for table in view.renderedTables {
            guard let rect = view.tableRect(table) else { continue }
            let offsets = rect.height + 8 <= height ? [] : table.layout.pageBreaks
            let bounds = [rect.minY] + offsets.map { rect.minY + $0 } + [rect.maxY]
            edges.append(contentsOf: bounds)
            keepTogether += zip(bounds, bounds.dropFirst()).map { $0...$1 }
        }
        for heading in view.paperHeadingRanges {
            let following = NSRange(location: NSMaxRange(heading), length: text.length - NSMaxRange(heading))
            let next = text.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted, range: following)
            guard next.location != NSNotFound else { continue }
            let start = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.location), effectiveRange: nil)
            let end = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: next.location), effectiveRange: nil)
            var bottom = end.maxY + origin
            if let table = view.renderedTables.first(where: { NSLocationInRange(next.location, $0.firstLine) }),
               let rect = view.tableRect(table), rect.height + 8 > height,
               let firstBreak = table.layout.pageBreaks.first {
                bottom = rect.minY + firstBreak
            }
            if bottom - (start.minY + origin) <= height {
                keepTogether.append((start.minY + origin)...bottom)
            }
        }
        let protected = keepTogether.sorted { $0.lowerBound < $1.lowerBound }
        var safe: [CGFloat] = []
        var first = 0
        var protectedEnd: CGFloat = 0
        for edge in Set(edges).sorted() where edge > 0 && edge < usedHeight {
            while first < protected.count, protected[first].lowerBound < edge - 0.01 {
                protectedEnd = max(protectedEnd, protected[first].upperBound)
                first += 1
            }
            if edge >= protectedEnd - 0.01 { safe.append(edge) }
        }
        var pages: [NSRect] = []
        var top: CGFloat = 0
        var candidate = 0
        while top < usedHeight {
            let limit = top + height
            while candidate < safe.count, safe[candidate] <= limit { candidate += 1 }
            let bottom: CGFloat
            if usedHeight <= limit { bottom = usedHeight }
            else if candidate > 0, safe[candidate - 1] > top + 0.5 { bottom = safe[candidate - 1] }
            else { bottom = limit }
            pages.append(NSRect(x: 0, y: top, width: width, height: bottom - top))
            top = bottom
        }
        return pages
    }
}
