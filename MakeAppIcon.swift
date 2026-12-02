import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func renderIcon(size: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    let tile = CGRect(x: 88, y: 88, width: 848, height: 848)
    let silhouette = CGPath(roundedRect: tile, cornerWidth: 196, cornerHeight: 196, transform: nil)
    context.saveGState()
    context.addPath(silhouette)
    context.clip()
    let colors = [
        CGColor(red: 0.13, green: 0.17, blue: 0.38, alpha: 1),
        CGColor(red: 0.34, green: 0.38, blue: 0.91, alpha: 1),
    ]
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil)!
    context.drawLinearGradient(
        gradient, start: CGPoint(x: 760, y: 88), end: CGPoint(x: 240, y: 936),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    context.restoreGState()

    let points = [
        CGPoint(x: 246, y: 494), CGPoint(x: 374, y: 494), CGPoint(x: 447, y: 660),
        CGPoint(x: 550, y: 364), CGPoint(x: 622, y: 494), CGPoint(x: 778, y: 494),
    ]
    context.setStrokeColor(CGColor(gray: 1, alpha: 1))
    context.setLineWidth(62)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.addLines(between: points)
    context.strokePath()
    return context.makeImage()!
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for size in [16, 32, 128, 256, 512] {
    for density in [1, 2] {
        let suffix = density == 2 ? "@2x" : ""
        let url = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, renderIcon(size: size * density), nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
