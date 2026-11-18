// Renders the iPhone Audio Bridge app icon.
// Usage: swift tools/make_icon.swift <out-dir>
// Writes icon-ios-1024.png (full-bleed square; iOS applies the mask) and
// icon-mac-1024.png (macOS-style rounded square with margin and shadow).
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let size: CGFloat = 1024

func render(mac: Bool) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS icon grid: 824 pt body centred in 1024, corner radius ~185.
    let body = mac ? CGRect(x: 100, y: 100, width: 824, height: 824) : CGRect(x: 0, y: 0, width: size, height: size)
    let radius: CGFloat = mac ? 185 : 0
    let path = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    if mac {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28,
                      color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.addPath(path); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
        ctx.restoreGState()
    }

    // Background: deep indigo -> violet -> teal diagonal gradient.
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let colors = [NSColor(srgbRed: 0.16, green: 0.10, blue: 0.45, alpha: 1).cgColor,
                  NSColor(srgbRed: 0.42, green: 0.22, blue: 0.85, alpha: 1).cgColor,
                  NSColor(srgbRed: 0.10, green: 0.75, blue: 0.80, alpha: 1).cgColor] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: body.minX, y: body.maxY),
                           end: CGPoint(x: body.maxX, y: body.minY), options: [])

    // Soft glow behind the glyph.
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                          colors: [NSColor.white.withAlphaComponent(0.28).cgColor,
                                   NSColor.white.withAlphaComponent(0).cgColor] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: body.midX, y: body.midY), startRadius: 0,
                           endCenter: CGPoint(x: body.midX, y: body.midY), endRadius: body.width * 0.55, options: [])

    // Glyph: iPhone with sound waves (SF Symbol), white.
    let pt = body.width * 0.50
    // Monochrome (outlined screen), tinted white via sourceAtop.
    let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .medium)
    if let sym = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) {
        let s = sym.size
        let scale = min(body.width * 0.74 / s.width, body.height * 0.62 / s.height)
        let w = s.width * scale, h = s.height * scale
        let tinted = NSImage(size: NSSize(width: w, height: h), flipped: false) { r in
            sym.draw(in: r)
            NSColor.white.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: CGRect(x: body.midX - w / 2, y: body.midY - h / 2, width: w, height: h))
    }
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for (mac, name) in [(false, "icon-ios-1024.png"), (true, "icon-mac-1024.png")] {
    let data = render(mac: mac).representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: outDir).appendingPathComponent(name))
    print("wrote \(name)")
}
