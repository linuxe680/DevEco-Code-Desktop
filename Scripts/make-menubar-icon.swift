import AppKit
import Foundation

// Renders Resources/MenuBarIcon.png (18×18) and MenuBarIcon@2x.png (36×36):
// the cobra mark from snake-cobra.svg, flattened to a monochrome silhouette
// on a transparent background so it can be used as a menu-bar template image
// (`isTemplate = true` lets macOS tint it for the light/dark menu bar).
//
// Usage: swift Scripts/make-menubar-icon.swift Resources

let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let svgURL = resources.appendingPathComponent("menu-snake.svg")
guard let svg = NSImage(contentsOf: svgURL) else {
    fatalError("Could not read \(svgURL.path)")
}

let render = 1024
guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: render, pixelsHigh: render,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) else { fatalError("Could not create bitmap") }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: render, height: render).fill()
svg.draw(in: NSRect(x: 0, y: 0, width: render, height: render),
         from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()

guard let raw = rep.bitmapData else { fatalError("No bitmap data") }
let stride = rep.bytesPerRow

// The detailed game-icons cobra turns to mush at 18 px: thin limbs, the
// tongue and the scales vanish. Thicken the silhouette (a morphological max
// filter) so those hairlines merge into a bold, simple shape that survives the
// downscale, then keep only the mark's alpha.
let threshold = 40
var mask = [Bool](repeating: false, count: render * render)
for y in 0..<render {
    let row = raw.advanced(by: y * stride)
    for x in 0..<render {
        mask[y * render + x] = Int(row[x * 4 + 3]) > threshold
    }
}

let grow = 4 // the purpose-built mark is already bold; just soften the downscale
var horizontal = [Bool](repeating: false, count: render * render)
for y in 0..<render {
    let base = y * render
    for x in 0..<render where mask[base + x] {
        let lo = max(0, x - grow), hi = min(render - 1, x + grow)
        for dx in lo...hi { horizontal[base + dx] = true }
    }
}
var thickened = [Bool](repeating: false, count: render * render)
for y in 0..<render {
    for x in 0..<render where horizontal[y * render + x] {
        let lo = max(0, y - grow), hi = min(render - 1, y + grow)
        for dy in lo...hi { thickened[dy * render + x] = true }
    }
}

var minX = render, minY = render, maxX = -1, maxY = -1
for y in 0..<render {
    let row = raw.advanced(by: y * stride)
    for x in 0..<render {
        let p = row.advanced(by: x * 4)
        if thickened[y * render + x] {
            p[0] = 0; p[1] = 0; p[2] = 0; p[3] = 255
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        } else {
            p[3] = 0
        }
    }
}
guard maxX >= minX, maxY >= minY, let cg = rep.cgImage else { fatalError("Empty artwork") }
let crop = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
guard let glyph = cg.cropping(to: crop) else { fatalError("Could not crop artwork") }

func writeIcon(pixels: Int, to url: URL) {
    // Render straight into an exact-pixel bitmap: `NSImage.lockFocus()` would
    // scale by the screen's backing factor (2x on Retina) and double the file.
    guard let out = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: out) else {
        fatalError("Could not create output bitmap")
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.interpolationQuality = .high
    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: pixels, height: pixels).fill()
    // Nearly fill the box: the menu bar already adds its own padding, and a
    // slug of margin made the mark read smaller than the surrounding glyphs.
    let available = CGFloat(pixels) * 0.98
    let scale = min(available / crop.width, available / crop.height)
    let width = crop.width * scale
    let height = crop.height * scale
    let rect = NSRect(x: (CGFloat(pixels) - width) / 2,
                      y: (CGFloat(pixels) - height) / 2,
                      width: width, height: height)
    context.cgContext.draw(glyph, in: rect)
    NSGraphicsContext.restoreGraphicsState()

    guard let png = out.representation(using: .png, properties: [:]) else {
        fatalError("Could not encode PNG")
    }
    try! png.write(to: url)
    print("Wrote \(url.path) (\(pixels)×\(pixels))")
}

writeIcon(pixels: 36, to: resources.appendingPathComponent("MenuBarIcon@2x.png"))
writeIcon(pixels: 18, to: resources.appendingPathComponent("MenuBarIcon.png"))
