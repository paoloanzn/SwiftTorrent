// Build-time vector artwork, rendered at each native macOS icon resolution.
import AppKit

let directory = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        let context = NSGraphicsContext.current!.cgContext
        context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
        let tile = NSBezierPath(roundedRect: NSRect(x: 96, y: 96, width: 832, height: 832),
                                xRadius: 186, yRadius: 186)
        NSGradient(starting: NSColor(srgbRed: 0.06, green: 0.27, blue: 0.82, alpha: 1),
                   ending: NSColor(srgbRed: 0.04, green: 0.76, blue: 0.94, alpha: 1))!
            .draw(in: tile, angle: 75)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(88)
        context.move(to: CGPoint(x: 298, y: 496))
        context.addLine(to: CGPoint(x: 512, y: 282))
        context.addLine(to: CGPoint(x: 726, y: 496))
        context.move(to: CGPoint(x: 512, y: 718))
        context.addLine(to: CGPoint(x: 512, y: 306))
        context.strokePath()
        context.setLineWidth(48)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
        for x in [CGFloat(374), 650] {
            context.move(to: CGPoint(x: x, y: 674))
            context.addLine(to: CGPoint(x: x, y: 580))
        }
        context.strokePath()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try image.representation(using: .png, properties: [:])!.write(to: directory.appending(component: name))
    }
}
