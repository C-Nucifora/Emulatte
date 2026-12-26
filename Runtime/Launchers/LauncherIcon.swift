import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// An app's icon as Android sent it.
public struct AndroidIcon: Hashable, Sendable {
  /// The square to ask the guest for. It covers the icon body of a 1024-pixel
  /// Mac icon pixel for pixel, and every smaller size scales down from it.
  public static let requestedPixels = Int(LauncherIcon.fullBody)

  public let png: Data
  /// True for a full-bleed square that still needs a shape cut from it.
  public let adaptive: Bool

  public init(png: Data, adaptive: Bool) {
    self.png = png
    self.adaptive = adaptive
  }
}

/// Draws an Android icon in the shape, margins and shadow of a Mac app icon.
///
/// The numbers were fitted to the icons macOS 27 ships in Chess and Calculator,
/// which leave wider margins at small sizes. They are in 1024ths of the canvas.
public enum LauncherIcon {
  static let fullBody: CGFloat = 824
  private static let cornerRatio: CGFloat = 188 / 824
  private static let shadow = (drop: CGFloat(8), blur: CGFloat(32), opacity: CGFloat(0.2))
  /// How much of the plate an icon with its own outline fills.
  private static let legacyRatio: CGFloat = 0.75
  /// The guest sends at most 1024. The limit stops a small file that decodes to
  /// gigabytes.
  private static let maximumPixels = 2048

  static func body(pixels: Int) -> CGFloat {
    switch pixels {
    case ..<32: 780
    case ..<128: 800
    case ..<256: 820
    default: fullBody
    }
  }

  /// One size of the icon, for showing on screen.
  public static func image(
    _ icon: AndroidIcon, pixels: Int
  ) throws(AppLauncherError) -> CGImage {
    try Artwork(icon).draw(pixels: pixels)
  }

  /// Every size an `.icns` file can hold, from 16 points to 512 points at 2x.
  /// The last one also serves 1024 points at 1x. The format has nothing larger.
  public static func icns(
    _ icon: AndroidIcon, badge: LauncherOwner? = nil
  ) throws(AppLauncherError) -> Data {
    let artwork = try Artwork(icon, badge: badge)
    let variants = [16, 32, 128, 256, 512].flatMap { [(points: $0, scale: 1), ($0, 2)] }
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output, UTType.icns.identifier as CFString, variants.count, nil)
    else { throw .invalidIcon }
    var drawn: [Int: CGImage] = [:]
    for (points, scale) in variants {
      let pixels = points * scale
      let image: CGImage
      if let earlier = drawn[pixels] {
        image = earlier
      } else {
        image = try artwork.draw(pixels: pixels)
        drawn[pixels] = image
      }
      let properties = [
        kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale,
      ]
      CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    }
    guard CGImageDestinationFinalize(destination) else { throw .invalidIcon }
    return output as Data
  }

  private struct Artwork {
    let source: CGImage
    let adaptive: Bool
    /// A white glyph would vanish on the usual light plate.
    let needsDarkPlate: Bool
    let badge: LauncherOwner?

    init(_ icon: AndroidIcon, badge: LauncherOwner? = nil) throws(AppLauncherError) {
      self.badge = badge
      guard let file = CGImageSourceCreateWithData(icon.png as CFData, nil),
        CGImageSourceGetType(file) as String? == UTType.png.identifier,
        let properties = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        1...maximumPixels ~= width, 1...maximumPixels ~= height,
        let image = CGImageSourceCreateImageAtIndex(file, 0, nil)
      else { throw .invalidIcon }
      source = image
      adaptive = icon.adaptive
      needsDarkPlate = icon.adaptive ? false : try Self.isNearlyWhite(image)
    }

    func draw(pixels: Int) throws(AppLauncherError) -> CGImage {
      let context = try LauncherIcon.context(pixels: pixels)
      let unit = CGFloat(pixels) / 1024
      let side = LauncherIcon.body(pixels: pixels) * unit
      let margin = (CGFloat(pixels) - side) / 2
      let body = CGRect(x: margin, y: margin, width: side, height: side)
      let shape = Path(
        roundedRect: body, cornerRadius: side * cornerRatio, style: .continuous
      ).cgPath

      // The layer casts one shadow from the finished icon. Shadows ignore the
      // context's transform, so the numbers are already in pixels.
      context.setShadow(
        offset: CGSize(width: 0, height: -shadow.drop * unit), blur: shadow.blur * unit,
        color: CGColor(gray: 0, alpha: shadow.opacity))
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      context.addPath(shape)
      context.clip()
      if adaptive {
        context.draw(source, in: fitted(in: body))
      } else {
        try fillPlate(context, body)
        let inset = side * (1 - legacyRatio) / 2
        context.draw(source, in: fitted(in: body.insetBy(dx: inset, dy: inset)))
      }
      context.endTransparencyLayer()
      if let badge { drawBadge(context, body, colour: badge.colour) }
      guard let image = context.makeImage() else { throw .invalidIcon }
      return image
    }

    /// A white-ringed dot in the lower right corner. Its colour comes from the
    /// instance, so all launchers of one instance have the same dot.
    private func drawBadge(_ context: CGContext, _ body: CGRect, colour: CGColor) {
      let size = body.width * 0.3
      let ring = CGRect(x: body.maxX - size, y: body.minY, width: size, height: size)
      context.setShadow(offset: .zero, blur: 0, color: nil)
      context.setFillColor(CGColor(gray: 1, alpha: 1))
      context.fillEllipse(in: ring)
      context.setFillColor(colour)
      context.fillEllipse(in: ring.insetBy(dx: size * 0.12, dy: size * 0.12))
    }

    private func fillPlate(_ context: CGContext, _ body: CGRect) throws(AppLauncherError) {
      let greys: [CGFloat] = needsDarkPlate ? [0.36, 0.22] : [1, 0.9]
      guard
        let gradient = CGGradient(
          colorSpace: CGColorSpaceCreateDeviceGray(),
          colorComponents: greys.flatMap { [$0, 1] }, locations: nil, count: 2)
      else { throw .invalidIcon }
      context.drawLinearGradient(
        gradient, start: CGPoint(x: body.midX, y: body.maxY),
        end: CGPoint(x: body.midX, y: body.minY), options: [])
    }

    /// Centres the image in `box` without stretching it.
    private func fitted(in box: CGRect) -> CGRect {
      let ratio = box.width / CGFloat(max(source.width, source.height))
      let width = CGFloat(source.width) * ratio
      let height = CGFloat(source.height) * ratio
      return CGRect(
        x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
    }

    private static func isNearlyWhite(_ image: CGImage) throws(AppLauncherError) -> Bool {
      let side = 32
      let context = try LauncherIcon.context(pixels: side)
      context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
      guard let data = context.data else { throw .invalidIcon }
      let bytes = data.assumingMemoryBound(to: UInt8.self)
      var colour = 0
      var alpha = 0
      for row in 0..<side {
        for column in 0..<side {
          let pixel = bytes + row * context.bytesPerRow + column * 4
          colour += Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])
          alpha += Int(pixel[3])
        }
      }
      // The colours are premultiplied, so their sum is already weighted by alpha.
      return alpha > 0 && Double(colour) / Double(alpha * 3) > 0.93
    }
  }

  private static func context(pixels: Int) throws(AppLauncherError) -> CGContext {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw .invalidIcon }
    context.interpolationQuality = .high
    return context
  }
}

extension LauncherOwner {
  /// The UUID is random, so its first byte spreads instances over the hues.
  fileprivate var colour: CGColor {
    guard case .instance(let id) = self else { return CGColor(gray: 0.4, alpha: 1) }
    let hue = CGFloat(id.uuid.0) / 256 * 6
    // One saturated and one dark channel, so white stands out against each hue.
    func channel(_ offset: CGFloat) -> CGFloat {
      let position = (hue + offset).truncatingRemainder(dividingBy: 6)
      return 0.1 + 0.7 * min(max(abs(position - 3) - 1, 0), 1)
    }
    return CGColor(srgbRed: channel(0), green: channel(4), blue: channel(2), alpha: 1)
  }
}

/// Keeps each package's finished icon until its version or its picture changes.
public actor LauncherIconCache {
  public struct Rendered: Sendable {
    let icns: Data
    let badged: Data?
    public let preview: CGImage

    /// The badge goes with the name of the instance.
    public func icns(for app: LauncherApp) -> Data {
      app.instanceName == nil ? icns : badged ?? icns
    }
  }

  private struct Entry {
    let version: Int64
    let source: AndroidIcon
    let badge: LauncherOwner?
    let rendered: Rendered
  }

  private let previewPixels: Int
  private var entries: [String: Entry] = [:]
  private(set) var renderCount = 0

  public init(previewPixels: Int) { self.previewPixels = previewPixels }

  public func render(
    _ icon: AndroidIcon, package: String, version: Int64, badge: LauncherOwner? = nil
  ) throws -> Rendered {
    if let entry = entries[package], entry.version == version, entry.source == icon,
      entry.badge == badge
    {
      return entry.rendered
    }
    let rendered = Rendered(
      icns: try LauncherIcon.icns(icon),
      badged: try badge.map { try LauncherIcon.icns(icon, badge: $0) },
      preview: try LauncherIcon.image(icon, pixels: previewPixels))
    entries[package] = Entry(version: version, source: icon, badge: badge, rendered: rendered)
    renderCount += 1
    return rendered
  }

  /// Drops the icons of packages that are gone.
  public func keep(_ packages: Set<String>) {
    entries = entries.filter { packages.contains($0.key) }
  }
}
