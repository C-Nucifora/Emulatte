// Draw the Emulatte icon at each native scale. No external artwork or fonts.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
  CGColor(
    colorSpace: space,
    components: [
      CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255,
      CGFloat(hex & 255) / 255, alpha,
    ])!
}

func rounded(_ rect: CGRect, top: CGFloat, bottom: CGFloat) -> CGPath {
  let path = CGMutablePath()
  let topLeft = CGPoint(x: rect.minX, y: rect.maxY)
  let topRight = CGPoint(x: rect.maxX, y: rect.maxY)
  let lowLeft = CGPoint(x: rect.minX, y: rect.minY)
  let lowRight = CGPoint(x: rect.maxX, y: rect.minY)
  path.move(to: CGPoint(x: rect.midX, y: rect.maxY))
  path.addArc(tangent1End: topRight, tangent2End: lowRight, radius: top)
  path.addArc(tangent1End: lowRight, tangent2End: lowLeft, radius: bottom)
  path.addArc(tangent1End: lowLeft, tangent2End: topLeft, radius: bottom)
  path.addArc(tangent1End: topLeft, tangent2End: topRight, radius: top)
  path.closeSubpath()
  return path
}

func icon(side: Int) -> CGImage {
  let c = CGContext(
    data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  let scale = CGFloat(side) / 1024
  c.scaleBy(x: scale, y: scale)
  // Dock list and menu sizes drop fine detail and enlarge the cup.
  let small = side <= 32

  // Shadows ignore the context transform, so scale them to the output size.
  func shadow(_ size: CGFloat, _ alpha: CGFloat) {
    c.setShadow(
      offset: CGSize(width: 0, height: -size * scale / 2), blur: size * scale,
      color: color(0x120704, alpha))
  }

  func fill(_ path: CGPath, _ top: UInt32, _ bottom: UInt32, depth: CGFloat) {
    let box = path.boundingBoxOfPath
    c.saveGState()
    shadow(depth, 0.42)
    c.addPath(path)
    c.setFillColor(color(bottom))
    c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(path)
    c.clip()
    c.drawLinearGradient(
      CGGradient(
        colorsSpace: space, colors: [color(top), color(bottom)] as CFArray, locations: nil)!,
      start: CGPoint(x: box.midX, y: box.maxY), end: CGPoint(x: box.midX, y: box.minY), options: [])
    c.restoreGState()
  }

  func window(
    _ path: CGPath, body: (UInt32, UInt32), bar: UInt32, barHeight: CGFloat,
    dot: UInt32, depth: CGFloat
  ) {
    fill(path, body.0, body.1, depth: depth)
    let box = path.boundingBoxOfPath
    c.saveGState()
    c.addPath(path)
    c.clip()
    c.setFillColor(color(bar))
    c.fill(CGRect(x: box.minX, y: box.maxY - barHeight, width: box.width, height: barHeight))
    c.restoreGState()
    guard !small else { return }
    c.setFillColor(color(dot))
    for index in 0..<3 {
      c.fillEllipse(
        in: CGRect(
          x: box.minX + 34 + CGFloat(index) * 42,
          y: box.maxY - barHeight / 2 - 13, width: 26, height: 26))
    }
  }

  fill(
    rounded(CGRect(x: 100, y: 100, width: 824, height: 824), top: 186, bottom: 186),
    0x6a3d2c, 0x26120e, depth: 26)

  if small {
    c.translateBy(x: 512, y: 512)
    c.scaleBy(x: 1.1, y: 1.1)
    c.translateBy(x: -512, y: -512)
  }

  // Small-size edges land on the 16 px grid after the 1.1x enlargement.
  let back =
    small
    ? CGRect(x: 222, y: 420, width: 436, height: 383)
    : CGRect(x: 196, y: 420, width: 462, height: 410)
  window(
    rounded(back, top: 54, bottom: 54),
    body: (0xd9975a, 0xb06c3b), bar: 0xf0bd83, barHeight: small ? 116 : 84, dot: 0x7a432a,
    depth: 30)

  if !small {
    c.saveGState()
    shadow(14, 0.3)
    c.setStrokeColor(color(0xfff6e6))
    c.setLineWidth(26)
    c.setLineCap(.round)
    for x: CGFloat in [444, 536] {
      c.move(to: CGPoint(x: x, y: 656))
      c.addCurve(
        to: CGPoint(x: x, y: 730),
        control1: CGPoint(x: x - 26, y: 682), control2: CGPoint(x: x + 26, y: 704))
      c.strokePath()
    }
    c.restoreGState()
  }

  // The handle and saucer sit under the cup so the three read as one silhouette.
  c.saveGState()
  shadow(36, 0.45)
  c.setStrokeColor(color(0xf7e6ca))
  c.setLineWidth(small ? 76 : 56)
  c.strokeEllipse(in: CGRect(x: 604, y: 346, width: 196, height: 196))
  c.restoreGState()
  let saucer =
    small
    ? CGRect(x: 222, y: 163, width: 524, height: 58)
    : CGRect(x: 226, y: 200, width: 528, height: 44)
  fill(rounded(saucer, top: 22, bottom: 22), 0xfff3df, 0xe8cda6, depth: 24)
  let cup =
    small
    ? CGRect(x: 280, y: 279, width: 420, height: 349)
    : CGRect(x: 280, y: 262, width: 420, height: 374)
  window(
    rounded(cup, top: 42, bottom: 172),
    body: (0xfffaf0, 0xf0d9b6), bar: 0x472216, barHeight: small ? 116 : 92, dot: 0xf0bd83,
    depth: 44)

  return c.makeImage()!
}

for points in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let suffix = scale == 1 ? "" : "@2x"
    let url = output.appending(path: "icon_\(points)x\(points)\(suffix).png")
    let file = CGImageDestinationCreateWithURL(
      url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(file, icon(side: points * scale), nil)
    guard CGImageDestinationFinalize(file) else { exit(1) }
  }
}
