// Draws Utter's app icon (1024 px PNG): a dark rounded square with a white waveform.
// Usage: swift packaging/icon/make-icon.swift out.png   (scripts/make-icon.sh turns it into AppIcon.icns)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon-1024.png"

let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
  fatalError("no bitmap context")
}

func gray(_ v: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: v, green: v, blue: v, alpha: a) }

// macOS icon grid: an 824 px body centered on the 1024 px canvas, leaving room for the shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: gray(0, 0.35))
ctx.addPath(shape)
ctx.setFillColor(gray(0.08))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
let gradient = CGGradient(colorsSpace: space, colors: [gray(0.17), gray(0.06)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: body.maxY), end: CGPoint(x: 512, y: body.minY), options: [])
ctx.restoreGState()

// The waveform: rounded bars, like a voice level meter.
let heights: [CGFloat] = [0.24, 0.50, 0.82, 1.0, 0.66, 0.40, 0.20]
let barWidth: CGFloat = 44
let gap: CGFloat = 38
let maxHeight: CGFloat = 440
let total = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
var x = (CGFloat(size) - total) / 2
ctx.setFillColor(gray(1))
for h in heights {
  let height = max(barWidth, h * maxHeight)
  let bar = CGRect(x: x, y: (CGFloat(size) - height) / 2, width: barWidth, height: height)
  ctx.addPath(CGPath(roundedRect: bar, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
  ctx.fillPath()
  x += barWidth + gap
}

let image = ctx.makeImage()!
let url = URL(fileURLWithPath: out)
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
  fatalError("cannot write \(out)")
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(out)") }
