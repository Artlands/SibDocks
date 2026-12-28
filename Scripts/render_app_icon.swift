import AppKit

// Pack the checked-in artwork for Finder and System Settings at 1x and 2x.
let assets = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Assets")
let source = assets.appendingPathComponent("SibDocks.png")
// Builds render directly into their own staging bundle. Running the script
// without arguments refreshes the checked-in Finder icon.
let destination = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
    ?? assets.appendingPathComponent("AppIcon.icns")
let files = FileManager.default
let iconset = files.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).iconset")
try files.createDirectory(at: iconset, withIntermediateDirectories: false)
defer { try? files.removeItem(at: iconset) }

guard let artwork = NSBitmapImageRep(data: try Data(contentsOf: source))?.cgImage,
      artwork.width == artwork.height, artwork.width >= 1024 else {
    fatalError("Expected square artwork of at least 1024 pixels at \(source.path)")
}

// At Finder's smallest sizes the artwork's gaps shrink below a pixel.
// Draw the mark on the pixel grid so both dots stay distinct.
func drawSmallIcon(in context: CGContext, size: CGFloat) {
    let tile = CGRect(x: 0, y: 0, width: size, height: size).insetBy(dx: size * 0.1, dy: size * 0.1)
    let radius = size * 0.19
    context.setFillColor(gray: 0.14, alpha: 1)
    context.addPath(CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil))
    context.fillPath()

    let diameter = size / 8
    let x: CGFloat = size == 16 ? 3 : 7
    let y = size / 2 + 1
    let bar = CGRect(x: x, y: y, width: size - 2 * x - diameter - 1, height: diameter)
    let dot = CGRect(x: size - x - diameter, y: y, width: diameter, height: diameter)
    context.setFillColor(gray: 1, alpha: 1)
    for _ in 0..<2 {
        context.addPath(CGPath(roundedRect: bar, cornerWidth: diameter / 2, cornerHeight: diameter / 2, transform: nil))
        context.fillPath()
        context.fillEllipse(in: dot)
        context.translateBy(x: size, y: size)
        context.scaleBy(x: -1, y: -1)
    }
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let size = CGFloat(pixels)
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { fatalError("Cannot create \(pixels)px icon context") }
        if pixels <= 32 {
            drawSmallIcon(in: context, size: size)
        } else {
            // The source includes transparent space. At 90% its graphite tile
            // occupies about 824 points of the 1024-point macOS icon canvas.
            let inset = size * 0.05
            context.interpolationQuality = .high
            context.draw(artwork, in: CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset))
        }
        guard let image = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { fatalError("Cannot encode \(pixels)px icon") }
        let suffix = scale == 2 ? "@2x" : ""
        try png.write(to: iconset.appendingPathComponent("icon_\(points)x\(points)\(suffix).png"))
    }
}

let pack = Process()
pack.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
pack.arguments = ["-c", "icns", "-o", destination.path, iconset.path]
try pack.run()
pack.waitUntilExit()
if pack.terminationStatus != 0 { throw CocoaError(.fileWriteUnknown) }
