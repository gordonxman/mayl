// Draws Mayl's app icon into Mayl/Assets.xcassets/AppIcon.appiconset:
// a white outline envelope on a black circle, on a blue square (the system rounds it).
// Run from the project folder after changing the design:  xcrun swift tools/makeicon.swift
import AppKit

let dir = URL(fileURLWithPath: "Mayl/Assets.xcassets/AppIcon.appiconset")

func render(_ px: Int, circle: Bool) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // Background: a blue square to the edges (macOS and iOS round it off; without it macOS
    // puts the icon on a grey tile), with a black circle filling 88% of it.
    NSColor(srgbRed: 0x3C / 255.0, green: 0xAA / 255.0, blue: 0xFC / 255.0, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: s, height: s).fill()
    let d = s * 0.88
    NSColor.black.setFill()
    NSBezierPath(ovalIn: NSRect(x: (s - d) / 2, y: (s - d) / 2, width: d, height: d)).fill()

    // Envelope, sized from the circle: 68% wide, 48% high.
    let unit = d
    let w = unit * 0.68, h = unit * 0.48
    let line = unit * 0.05
    let body = NSRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h)
    NSColor.white.setStroke()
    let outline = NSBezierPath(roundedRect: body.insetBy(dx: line / 2, dy: line / 2),
                               xRadius: unit * 0.06, yRadius: unit * 0.06)
    outline.lineWidth = line
    outline.stroke()

    // The flap: a V from the top corners to just below the middle
    let flap = NSBezierPath()
    let inset = line * 0.9
    flap.move(to: NSPoint(x: body.minX + inset, y: body.maxY - inset))
    flap.line(to: NSPoint(x: body.midX, y: body.maxY - h * 0.47))
    flap.line(to: NSPoint(x: body.maxX - inset, y: body.maxY - inset))
    flap.lineWidth = line
    flap.lineJoinStyle = .round
    flap.lineCapStyle = .round
    flap.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "mac_\(pt)@\(scale)x.png"
        try! render(pt * scale, circle: true).write(to: dir.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
try! render(1024, circle: false).write(to: dir.appendingPathComponent("ios_1024.png"))
images.append(["idiom": "universal", "platform": "ios", "size": "1024x1024", "filename": "ios_1024.png"])

let json: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try! JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    .write(to: dir.appendingPathComponent("Contents.json"))
print("Wrote \(images.count) icons")
