// Intersect brand renderer. Draws the approved mark and the app icon with Core
// Graphics, using the same numbers as the SVG masters in this directory.
// (NSImage's SVG path is not used: the gradient is coded here, so it is exact.)
//
// Usage (from the repository root):
//   swift Packaging/Branding/render.swift mark <out.png> <width> <height> <scale> <white|dark> <none|black|white>
//   swift Packaging/Branding/render.swift icon <out.png> <size>
//
// mark: the mark centred on a width x height canvas; one mark unit is <scale> px.
// icon: the 1024-unit app icon design drawn at <size> x <size> px.

import CoreGraphics
import Foundation
import ImageIO

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let usage = """
usage: render.swift mark <out.png> <width> <height> <scale> <white|dark> <none|black|white>
       render.swift icon <out.png> <size>
"""

// Stops of the global fade (the SVG mask gradient, offset -> opacity). The mask is
// always white: only its alpha matters, so it is the same in every variant.
let fadeStops: [(location: CGFloat, alpha: CGFloat)] = [
    (0.0, 0.18), (0.2, 0.5), (0.4, 1.0), (0.6, 1.0), (0.8, 0.5), (1.0, 0.18),
]

// Stops of the local sheen (offset -> opacity), in the ink colour. The gradient runs
// along each square's own rotated x axis, so the band is diagonal on screen.
let sheenStops: [(location: CGFloat, alpha: CGFloat)] = [
    (0.0, 0.45), (0.3, 0.7), (0.5, 1.0), (0.7, 0.7), (1.0, 0.45),
]

// Draws the two rotated rounded squares in mark units (y down). The caller sets the
// transform. Each square is stroked with the local sheen (in its own rotated
// coordinate system), composited over both squares inside a transparency layer.
// The global fade then keeps only the layer's alpha, multiplied by the horizontal
// fade in mark space. Result: alpha = sheen (over both squares) x global fade.
func drawMark(_ ctx: CGContext, red: CGFloat, green: CGFloat, blue: CGFloat) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let sheenColours = sheenStops.map { CGColor(srgbRed: red, green: green, blue: blue, alpha: $0.alpha) } as CFArray
    let sheenLocations = sheenStops.map { $0.location }
    guard let sheen = CGGradient(colorsSpace: space, colors: sheenColours, locations: sheenLocations) else {
        fail("cannot create sheen gradient")
    }
    // The fade is white (only its alpha is used), as the SVG mask is.
    let fadeColours = fadeStops.map { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: $0.alpha) } as CFArray
    let fadeLocations = fadeStops.map { $0.location }
    guard let fade = CGGradient(colorsSpace: space, colors: fadeColours, locations: fadeLocations) else {
        fail("cannot create fade gradient")
    }
    let extend: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    let c = CGFloat(0.5.squareRoot()), s = CGFloat(0.5.squareRoot())

    ctx.saveGState()
    ctx.setBlendMode(.normal)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    for tx in [CGFloat(-30), CGFloat(30)] {
        // SVG "translate(tx 0) rotate(45)": p -> R(45 degrees) p + (tx, 0).
        var transform = CGAffineTransform(a: c, b: s, c: -s, d: c, tx: tx, ty: 0)
        let square = CGPath(roundedRect: CGRect(x: -40, y: -40, width: 80, height: 80),
                            cornerWidth: 11, cornerHeight: 11, transform: &transform)
        ctx.saveGState()
        ctx.addPath(square)
        ctx.setLineWidth(10)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        // The square's own rotated coordinate system: the sheen runs along its x axis.
        ctx.concatenate(CGAffineTransform(a: c, b: s, c: -s, d: c, tx: tx, ty: 0))
        ctx.drawLinearGradient(sheen, start: CGPoint(x: -96, y: 0), end: CGPoint(x: 96, y: 0), options: extend)
        ctx.restoreGState()
    }
    // Global fade in mark space: keeps the layer where the fade is opaque.
    ctx.setBlendMode(.destinationIn)
    ctx.drawLinearGradient(fade, start: CGPoint(x: -96, y: 0), end: CGPoint(x: 96, y: 0), options: extend)
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func makeContext(width: Int, height: Int) -> CGContext {
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fail("cannot create \(width)x\(height) context")
    }
    return ctx
}

func writePNG(_ ctx: CGContext, to path: String) {
    guard let image = ctx.makeImage() else { fail("cannot make image") }
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                     "public.png" as CFString, 1, nil) else {
        fail("cannot create \(path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fail("cannot write \(path)") }
}

let args = CommandLine.arguments
guard args.count >= 2 else { fail(usage) }

switch args[1] {
case "mark":
    guard args.count == 8, let width = Int(args[3]), let height = Int(args[4]),
          let scale = Double(args[5]), width > 0, height > 0, scale > 0 else { fail(usage) }
    let ink: (CGFloat, CGFloat, CGFloat)
    switch args[6] {
    case "white": ink = (1, 1, 1)
    case "dark": ink = (0x1D / 255, 0x1D / 255, 0x1F / 255)  // #1D1D1F
    default: fail(usage)
    }
    let ctx = makeContext(width: width, height: height)
    switch args[7] {
    case "none": break
    case "black":
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    case "white":
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    default: fail(usage)
    }
    // Mark space: origin at the canvas centre, y down, one unit = scale px.
    ctx.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
    ctx.scaleBy(x: CGFloat(scale), y: CGFloat(-scale))
    drawMark(ctx, red: ink.0, green: ink.1, blue: ink.2)
    writePNG(ctx, to: args[2])

case "icon":
    guard args.count == 4, let size = Int(args[3]), size > 0 else { fail(usage) }
    let ctx = makeContext(width: size, height: size)
    // Design space: 1024 x 1024 units, y down.
    let k = CGFloat(size) / 1024
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: k, y: -k)
    // Tile: 824 square at (100, 100), corner radius 185, #2A2C30.
    ctx.setFillColor(CGColor(srgbRed: 0x2A / 255, green: 0x2C / 255, blue: 0x30 / 255, alpha: 1))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                       cornerWidth: 185, cornerHeight: 185, transform: nil))
    ctx.fillPath()
    // Mark: 220-unit proportion scaled to 824, centred at (512, 512), in white.
    ctx.translateBy(x: 512, y: 512)
    let m = CGFloat(824.0 / 220.0)
    ctx.scaleBy(x: m, y: m)
    drawMark(ctx, red: 1, green: 1, blue: 1)
    writePNG(ctx, to: args[2])

default:
    fail(usage)
}
