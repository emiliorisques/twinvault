// swift draw-images.swift: draws the pictures in Plugin/images again.
import AppKit

func save(_ name: String, _ side: Int, _ draw: (CGFloat) -> Void) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGFloat(side))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!
        .write(to: URL(fileURLWithPath: "Plugin/images/\(name).png"))
}

func text(_ string: String, _ size: CGFloat, _ color: NSColor, x: CGFloat, y: CGFloat) {
    let value = NSAttributedString(string: string, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: .bold), .foregroundColor: color
    ])
    value.draw(at: NSPoint(x: x - value.size().width / 2, y: y - value.size().height / 2))
}

func circle(_ side: CGFloat, _ radius: CGFloat, y: CGFloat, _ color: NSColor, filled: Bool) {
    let path = NSBezierPath(ovalIn: NSRect(
        x: (side / 2) - radius, y: y - radius, width: radius * 2, height: radius * 2
    ))
    color.set()
    path.lineWidth = side * 0.045
    if filled { path.fill() } else { path.stroke() }
}

// Each face differs in word and shape too, not only in colour.
func key(_ name: String, _ back: NSColor, _ front: NSColor, _ word: String, _ symbol: String?, filled: Bool) {
    for (suffix, side) in [("", 72), ("@2x", 144)] {
        save(name + suffix, side) { s in
            back.setFill()
            NSRect(x: 0, y: 0, width: s, height: s).fill()
            circle(s, s * 0.2, y: s * 0.62, front, filled: filled)
            if let symbol { text(symbol, s * 0.26, filled ? back : front, x: s / 2, y: s * 0.62) }
            text(word, s * 0.145, front, x: s / 2, y: s * 0.2)
        }
    }
}

let grey = NSColor(white: 0.62, alpha: 1)
key("recording", NSColor(red: 0.80, green: 0.04, blue: 0.06, alpha: 1), .white, "GRABANDO", nil, filled: true)
key("problem", NSColor(red: 1, green: 0.66, blue: 0, alpha: 1), .black, "REVISA", "!", filled: true)
key("idle", NSColor(white: 0.13, alpha: 1), grey, "SIN GRABAR", nil, filled: false)
key("closed", .black, NSColor(white: 0.4, alpha: 1), "CERRADO", "×", filled: false)
key("unknown", NSColor(white: 0.13, alpha: 1), .white, "SIN DATOS", "?", filled: false)

for (suffix, scale) in [("", 1), ("@2x", 2)] {
    save("icon" + suffix, 20 * scale) { s in circle(s, s * 0.32, y: s / 2, .white, filled: true) }
    save("plugin" + suffix, 256 * scale) { s in
        NSColor(red: 0.80, green: 0.04, blue: 0.06, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: s, height: s).fill()
        circle(s, s * 0.25, y: s / 2, .white, filled: true)
    }
}
