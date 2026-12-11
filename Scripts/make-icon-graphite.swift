import AppKit
import Foundation

// Renders the alternate graphite app icon master PNG (2048×2048).
// Uses the same cobra artwork and grid as Scripts/make-icon.swift, with a
// cooler neutral tile and a subtle inner highlight.

let logical: CGFloat = 1024
let scale: CGFloat = 2
let size = logical * scale
let canvas = NSSize(width: size, height: size)

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let svgURL = output.deletingLastPathComponent().appendingPathComponent("snake-cobra.svg")

guard let svg = NSImage(contentsOf: svgURL) else {
    fatalError("Could not read \(svgURL.path)")
}

let svgPixels = 2048
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: svgPixels, pixelsHigh: svgPixels,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { fatalError("Could not create bitmap") }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: svgPixels, height: svgPixels).fill()
svg.draw(in: NSRect(x: 0, y: 0, width: svgPixels, height: svgPixels),
         from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()

guard let raw = rep.bitmapData else { fatalError("No bitmap data") }
let bytesPerRow = rep.bytesPerRow

for y in 0..<svgPixels {
    let row = raw.advanced(by: y * bytesPerRow)
    for x in 0..<svgPixels {
        let pixel = row.advanced(by: x * 4)
        pixel[0] = 255
        pixel[1] = 255
        pixel[2] = 255
    }
}

var minX = svgPixels, minY = svgPixels, maxX = -1, maxY = -1
for y in 0..<svgPixels {
    let row = raw.advanced(by: y * bytesPerRow)
    for x in 0..<svgPixels {
        if row[x * 4 + 3] > 8 {
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
    }
}
guard maxX >= minX, maxY >= minY else { fatalError("Empty artwork") }
let artWidth = CGFloat(maxX - minX + 1)
let artHeight = CGFloat(maxY - minY + 1)

let image = NSImage(size: canvas)
image.lockFocus()

let inset: CGFloat = 100
let rect = NSRect(x: inset * scale, y: inset * scale,
                  width: (logical - inset * 2) * scale,
                  height: (logical - inset * 2) * scale)
let radius: CGFloat = 190 * scale
let squircle = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
let baseColor = NSColor(srgbRed: 0x30 / 255.0, green: 0x34 / 255.0, blue: 0x3A / 255.0, alpha: 1)
baseColor.setFill()
squircle.fill()

let highlight = NSBezierPath(roundedRect: NSRect(x: rect.minX + 18 * scale, y: rect.midY,
                                                 width: rect.width - 36 * scale,
                                                 height: rect.height / 2 - 18 * scale),
                             xRadius: radius * 0.72, yRadius: radius * 0.72)
NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.05).setFill()
highlight.fill()

let targetHeight = 640 * scale
let targetWidth = targetHeight * (artWidth / artHeight)
let targetRect = NSRect(
    x: (size - targetWidth) / 2,
    y: (size - targetHeight) / 2,
    width: targetWidth,
    height: targetHeight
)

if let cg = rep.cgImage,
   let cropped = cg.cropping(to: CGRect(x: minX, y: minY,
                                         width: maxX - minX + 1,
                                         height: maxY - minY + 1)) {
    NSGraphicsContext.current?.cgContext.interpolationQuality = .high
    NSGraphicsContext.current?.cgContext.draw(cropped, in: targetRect)
}

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Could not render PNG")
}
try png.write(to: output)
print("Wrote \(output.path) (\(Int(size))×\(Int(size)))")
