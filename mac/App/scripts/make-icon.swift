// Renders Central's app icon (graphite tile, three list rules, the marigold
// cursor) into an .iconset. Run by build-app.sh; no design tools required.
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let tile = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.18, blue: 0.21, alpha: 1),
                        NSColor(srgbRed: 0.09, green: 0.10, blue: 0.12, alpha: 1)])!.draw(in: path, angle: -90)
    let paper = NSColor(srgbRed: 0.93, green: 0.94, blue: 0.95, alpha: 1)
    let rows: [(CGFloat, CGFloat, CGFloat)] = [(0.62, 0.50, 0.92), (0.47, 0.56, 0.38), (0.32, 0.44, 0.38)]
    for (i, (y, w, a)) in rows.enumerated() {
        let h = s * 0.055
        let x = s * 0.34
        let r = NSRect(x: x, y: s * y, width: s * w * (i == 0 ? 1 : 0.85), height: h)
        paper.withAlphaComponent(a).setFill()
        NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
    }
    let bar = NSRect(x: s * 0.235, y: s * 0.56, width: s * 0.05, height: s * 0.17)
    NSColor(srgbRed: 0.957, green: 0.69, blue: 0.125, alpha: 1).setFill()
    NSBezierPath(roundedRect: bar, xRadius: bar.width / 2, yRadius: bar.width / 2).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
