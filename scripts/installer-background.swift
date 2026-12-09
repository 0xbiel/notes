import AppKit

let size = NSSize(width: 640, height: 360)
let image = NSImage(size: size, flipped: false) { bounds in
    let top = NSColor(srgbRed: 0.83, green: 0.87, blue: 0.96, alpha: 1)
    let bottom = NSColor(srgbRed: 0.96, green: 0.97, blue: 1, alpha: 1)
    NSGradient(starting: bottom, ending: top)?.draw(in: bounds, angle: 90)

    if let wordmark = NSImage(contentsOfFile: CommandLine.arguments[1]) {
        let width: CGFloat = 180
        let height = width * wordmark.size.height / wordmark.size.width
        wordmark.draw(in: NSRect(x: (size.width - width) / 2, y: 290, width: width, height: height))
    }

    let subtitle = "Drag Palladium to Applications" as NSString
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 17, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.15, green: 0.20, blue: 0.34, alpha: 1),
    ]
    let label = subtitle.size(withAttributes: attributes)
    subtitle.draw(at: NSPoint(x: (size.width - label.width) / 2, y: 250), withAttributes: attributes)

    let arrow = NSBezierPath()
    arrow.lineWidth = 2.5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 291, y: 162))
    arrow.line(to: NSPoint(x: 349, y: 162))
    arrow.move(to: NSPoint(x: 336, y: 175))
    arrow.line(to: NSPoint(x: 349, y: 162))
    arrow.line(to: NSPoint(x: 336, y: 149))
    NSColor(srgbRed: 0.30, green: 0.37, blue: 0.62, alpha: 1).setStroke()
    arrow.stroke()
    return true
}

guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let data = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Could not render the installer background.")
}
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
