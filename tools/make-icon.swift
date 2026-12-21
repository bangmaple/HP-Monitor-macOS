// Renders the HP app icon (blue disc, white italic "hp" wordmark on a white squircle) into an .iconset.
import AppKit
let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    // macOS icon grid: 824/1024 body with a soft shadow
    let inset = s * 100 / 1024, body = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.25); sh.shadowBlurRadius = s * 0.025; sh.shadowOffset = NSSize(width: 0, height: -s * 0.01)
    NSGraphicsContext.current?.saveGraphicsState(); sh.set()
    let sq = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
    NSGradient(colors: [NSColor(white: 1, alpha: 1), NSColor(calibratedRed: 0.86, green: 0.95, blue: 0.97, alpha: 1)])!.draw(in: sq, angle: -90)
    NSGraphicsContext.current?.restoreGraphicsState()
    // blue disc
    let d = body.width * 0.74
    let disc = NSRect(x: body.midX - d / 2, y: body.midY - d / 2, width: d, height: d)
    NSGradient(colors: [NSColor(calibratedRed: 0.00, green: 0.62, blue: 0.88, alpha: 1), NSColor(calibratedRed: 0.00, green: 0.45, blue: 0.75, alpha: 1)])!
        .draw(in: NSBezierPath(ovalIn: disc), angle: -90)
    // italic lowercase "hp"
    let fs = d * 0.62
    var font = NSFont.systemFont(ofSize: fs, weight: .black)
    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
    let para = NSMutableParagraphStyle(); para.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white, .paragraphStyle: para,
                                                .obliqueness: 0.22, .kern: -fs * 0.04]
    let str = NSAttributedString(string: "hp", attributes: attrs)
    let sz = str.size()
    str.draw(in: NSRect(x: disc.minX, y: disc.midY - sz.height / 2 + fs * 0.06, width: disc.width, height: sz.height))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (name, px) in [("16x16",16),("16x16@2x",32),("32x32",32),("32x32@2x",64),("128x128",128),("128x128@2x",256),("256x256",256),("256x256@2x",512),("512x512",512),("512x512@2x",1024)] {
    try! render(px).write(to: URL(fileURLWithPath: "\(out)/icon_\(name).png"))
}
