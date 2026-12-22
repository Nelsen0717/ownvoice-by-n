import AppKit

// Platform packaging only: preserve artwork, scale to icon sizes, apply the
// macOS rounded-tile mask. The generated source remains unchanged.
let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = URL(fileURLWithPath: CommandLine.arguments[2])
guard let source = NSImage(contentsOf: sourceURL) else { fatalError("Missing brand artwork") }
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
// Platform monochrome template: extract the ink of the approved flat artwork.
// No curves are redrawn. The source remains unchanged.
if CommandLine.arguments.count > 3 {
    guard let tiff = source.tiffRepresentation, let input = NSBitmapImageRep(data: tiff) else {
        fatalError("Cannot read brand ink")
    }
    var left = input.pixelsWide, top = input.pixelsHigh, right = 0, bottom = 0
    func opacity(_ x: Int, _ y: Int) -> CGFloat {
        guard let c = input.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
        let luminance = 0.2126*c.redComponent + 0.7152*c.greenComponent + 0.0722*c.blueComponent
        return max(0, min(1, (0.88-luminance)/0.60))
    }
    for y in 0..<input.pixelsHigh {
        for x in 0..<input.pixelsWide where opacity(x, y) > 0.05 {
            left = min(left, x); top = min(top, y); right = max(right, x); bottom = max(bottom, y)
        }
    }
    guard right > left, bottom > top,
          let mask = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: right-left+1,
              pixelsHigh: bottom-top+1, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
              isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
        fatalError("Cannot package brand template")
    }
    for y in top...bottom {
        for x in left...right {
            mask.setColor(NSColor(deviceRed: 0, green: 0, blue: 0, alpha: opacity(x,y)), atX: x-left, y: y-top)
        }
    }
    guard let data = mask.representation(using: .png, properties: [:]) else { fatalError("Cannot encode brand template") }
    try data.write(to: URL(fileURLWithPath: CommandLine.arguments[3]))
}
for logical in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = logical * scale
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size,
            pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: size * 4, bitsPerPixel: 32),
              let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else { fatalError("Icon canvas failed") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        graphics.imageInterpolation = .high
        let n = CGFloat(size)
        let tile = NSRect(x: n * 0.05, y: n * 0.05, width: n * 0.90, height: n * 0.90)
        NSBezierPath(roundedRect: tile, xRadius: n * 0.20, yRadius: n * 0.20).addClip()
        source.draw(in: tile, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("Icon encoding failed") }
        try png.write(to: destination.appendingPathComponent("icon_\(logical)x\(logical)\(suffix).png"))
    }
}
