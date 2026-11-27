// Draws MosaicoCam's app icon (1024×1024, full bleed: macOS masks it to its shape) and writes the
// AppIcon set into App/Assets.xcassets. Run: swift scripts/make_app_icon.swift
import AppKit

let side = 1024
func draw(into ctx: CGContext) {
    let s = CGFloat(side)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 255) / 255, CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, a])!
    }
    // Field: deep indigo to teal, with a soft light from the top left.
    let field = CGGradient(colorsSpace: space, colors: [color(0x241E5C), color(0x16315F), color(0x0B6E6E)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(field, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    let glow = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF, 0.22), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: s * 0.25, y: s * 0.85), startRadius: 0,
                           endCenter: CGPoint(x: s * 0.25, y: s * 0.85), endRadius: s * 0.7, options: [])

    let center = CGPoint(x: s / 2, y: s / 2 + 10)
    // Shadow under the lens body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -26), blur: 60, color: color(0x000000, 0.45))
    ctx.addEllipse(in: CGRect(x: center.x - 330, y: center.y - 330, width: 660, height: 660))
    ctx.setFillColor(color(0x101425))
    ctx.fillPath()
    ctx.restoreGState()

    // Metal ring.
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: center.x - 330, y: center.y - 330, width: 660, height: 660))
    ctx.addEllipse(in: CGRect(x: center.x - 268, y: center.y - 268, width: 536, height: 536))
    ctx.clip(using: .evenOdd)
    let metal = CGGradient(colorsSpace: space, colors: [color(0xF4F6FA), color(0x9AA3B5), color(0x5C6578), color(0xD9DEE8)] as CFArray,
                           locations: [0, 0.4, 0.7, 1])!
    ctx.drawLinearGradient(metal, start: CGPoint(x: center.x - 330, y: center.y + 330), end: CGPoint(x: center.x + 330, y: center.y - 330), options: [])
    ctx.restoreGState()

    // Glass: a 5×5 mosaic of tiles inside the lens, dark at the rim.
    ctx.saveGState()
    let glass = CGRect(x: center.x - 268, y: center.y - 268, width: 536, height: 536)
    ctx.addEllipse(in: glass)
    ctx.clip()
    ctx.setFillColor(color(0x0A0E1C))
    ctx.fill(glass)
    let palette: [UInt32] = [0x5B8CFF, 0x37D3C0, 0xFFB347, 0xFF6B8B, 0xA78BFA, 0x4FD1FF, 0x7CE38B]
    let tiles = 5, gap: CGFloat = 12
    let tile = (glass.width - gap * CGFloat(tiles + 1)) / CGFloat(tiles)
    for row in 0..<tiles {
        for col in 0..<tiles {
            let r = CGRect(x: glass.minX + gap + CGFloat(col) * (tile + gap), y: glass.minY + gap + CGFloat(row) * (tile + gap), width: tile, height: tile)
            let d = hypot(r.midX - center.x, r.midY - center.y) / 268
            let hex = palette[(row * 3 + col * 2 + row * col) % palette.count]
            ctx.setFillColor(color(hex, max(0.18, 0.95 - d * 0.75)))
            ctx.addPath(CGPath(roundedRect: r, cornerWidth: 18, cornerHeight: 18, transform: nil))
            ctx.fillPath()
        }
    }
    // Depth: darker towards the rim, a dark pupil in the middle.
    let vignette = CGGradient(colorsSpace: space, colors: [color(0x000000, 0), color(0x000000, 0.75)] as CFArray, locations: [0.45, 1])!
    ctx.drawRadialGradient(vignette, startCenter: center, startRadius: 0, endCenter: center, endRadius: 268, options: [])
    ctx.addEllipse(in: CGRect(x: center.x - 92, y: center.y - 92, width: 184, height: 184))
    ctx.setFillColor(color(0x05070F, 0.92))
    ctx.fillPath()
    ctx.addEllipse(in: CGRect(x: center.x - 92, y: center.y - 92, width: 184, height: 184))
    ctx.setStrokeColor(color(0x6F7FA8, 0.6))
    ctx.setLineWidth(6)
    ctx.strokePath()
    // Glass highlight.
    let shine = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF, 0.55), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.addEllipse(in: CGRect(x: center.x - 210, y: center.y + 40, width: 300, height: 190))
    ctx.clip()
    ctx.drawLinearGradient(shine, start: CGPoint(x: center.x - 120, y: center.y + 230), end: CGPoint(x: center.x - 20, y: center.y + 40), options: [])
    ctx.restoreGState()

    // A small "live" light, top right of the ring.
    let led = CGPoint(x: center.x + 250, y: center.y + 250)
    let ledGlow = CGGradient(colorsSpace: space, colors: [color(0x7CFFB0, 0.9), color(0x7CFFB0, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(ledGlow, startCenter: led, startRadius: 0, endCenter: led, endRadius: 70, options: [])
    ctx.addEllipse(in: CGRect(x: led.x - 26, y: led.y - 26, width: 52, height: 52))
    ctx.setFillColor(color(0x3DF08A))
    ctx.fillPath()
}

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
draw(into: NSGraphicsContext.current!.cgContext)
NSGraphicsContext.current = nil

let dir = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let master = rep.representation(using: .png, properties: [:])!
var images: [[String: String]] = []
for point in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = point * scale
        let name = "icon_\(point)x\(point)\(scale == 2 ? "@2x" : "").png"
        let small = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: small)
        NSGraphicsContext.current!.imageInterpolation = .high
        NSImage(data: master)!.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.current = nil
        try! small.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(point)x\(point)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys]).write(to: dir.appendingPathComponent("Contents.json"))
let catalog = URL(fileURLWithPath: "App/Assets.xcassets/Contents.json")
try! JSONSerialization.data(withJSONObject: ["info": ["author": "xcode", "version": 1]], options: [.prettyPrinted, .sortedKeys]).write(to: catalog)
print("Wrote \(dir.path)")
