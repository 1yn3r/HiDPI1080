import AppKit

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sizes = [16, 32, 128, 256, 512]

for size in sizes {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = graphics
        graphics.cgContext.scaleBy(x: CGFloat(pixels) / 512, y: CGFloat(pixels) / 512)

        func fill(_ rect: NSRect, radius: CGFloat, color: NSColor) {
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        fill(NSRect(x: 32, y: 32, width: 448, height: 448), radius: 106,
             color: NSColor(srgbRed: 0.07, green: 0.12, blue: 0.21, alpha: 1))
        fill(NSRect(x: 152, y: 198, width: 236, height: 165), radius: 28,
             color: NSColor(srgbRed: 0.19, green: 0.43, blue: 0.55, alpha: 1))
        fill(NSRect(x: 108, y: 162, width: 236, height: 165), radius: 28,
             color: NSColor(srgbRed: 0.30, green: 0.91, blue: 0.89, alpha: 1))
        fill(NSRect(x: 125, y: 181, width: 202, height: 128), radius: 12,
             color: NSColor(srgbRed: 0.07, green: 0.12, blue: 0.21, alpha: 1))
        fill(NSRect(x: 171, y: 127, width: 110, height: 17), radius: 8,
             color: NSColor(srgbRed: 0.30, green: 0.91, blue: 0.89, alpha: 1))
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 1 ? "" : "@2x"
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: file)
    }
}
