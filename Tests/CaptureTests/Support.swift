import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
import CoreVideo
import ImageIO
import IOSurface
import Testing

@testable import WindowCapture

struct Color: Equatable, CustomStringConvertible {
  let r, g, b: UInt8
  static let red = Color(r: 220, g: 30, b: 30)
  static let green = Color(r: 30, g: 200, b: 40)
  static let blue = Color(r: 40, g: 50, b: 210)
  static let white = Color(r: 255, g: 255, b: 255)
  static let black = Color(r: 0, g: 0, b: 0)
  var description: String { "(\(r), \(g), \(b))" }

  /// Video is lossy and goes through YCbCr and back.
  func isClose(to other: Color, within tolerance: Int = 16) -> Bool {
    abs(Int(r) - Int(other.r)) <= tolerance && abs(Int(g) - Int(other.g)) <= tolerance
      && abs(Int(b) - Int(other.b)) <= tolerance
  }
}

/// BGRA rows with padding and a fourth byte of zero, as a frame path may hand
/// them over.
struct Pixels {
  let width, height, bytesPerRow: Int
  var bytes: [UInt8]

  init(width: Int, height: Int, padding: Int = 16, color: (Int, Int) -> Color) {
    self.width = width
    self.height = height
    bytesPerRow = width * 4 + padding
    bytes = [UInt8](repeating: 0x7F, count: bytesPerRow * height)
    for y in 0..<height {
      for x in 0..<width {
        let value = color(x, y)
        let at = y * bytesPerRow + x * 4
        bytes[at] = value.b
        bytes[at + 1] = value.g
        bytes[at + 2] = value.r
        bytes[at + 3] = 0
      }
    }
  }

  init(width: Int, height: Int, _ color: Color) {
    self.init(width: width, height: height) { _, _ in color }
  }

  /// Red, green, blue and white quarters, clockwise from the top left.
  static func quarters(width: Int, height: Int) -> Pixels {
    Pixels(width: width, height: height) { x, y in
      switch (x < width / 2, y < height / 2) {
      case (true, true): .red
      case (false, true): .green
      case (false, false): .blue
      case (true, false): .white
      }
    }
  }

  func withFrame<Result>(_ body: (CaptureFrame) throws -> Result) throws -> Result {
    try bytes.withUnsafeBytes {
      try body(
        CaptureFrame(
          pixels: $0.baseAddress!, width: width, height: height, bytesPerRow: bytesPerRow))
    }
  }

  func surface() throws -> IOSurface {
    let surface = try #require(
      IOSurface(properties: [
        .width: width, .height: height, .bytesPerElement: 4,
        .pixelFormat: kCVPixelFormatType_32BGRA,
      ]))
    #expect(surface.lock(options: [], seed: nil) == 0)
    defer { surface.unlock(options: [], seed: nil) }
    bytes.withUnsafeBytes { source in
      for row in 0..<height {
        (surface.baseAddress + row * surface.bytesPerRow).copyMemory(
          from: source.baseAddress! + row * bytesPerRow, byteCount: width * 4)
      }
    }
    return surface
  }

  func pixelBuffer() throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, width, height, kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &created)
    let buffer = try #require(created)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let base = try #require(CVPixelBufferGetBaseAddress(buffer))
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    bytes.withUnsafeBytes { source in
      for row in 0..<height {
        (base + row * stride).copyMemory(
          from: source.baseAddress! + row * bytesPerRow, byteCount: width * 4)
      }
    }
    return buffer
  }
}

/// A decoded PNG, drawn into sRGB so that its pixels can be read.
struct Picture {
  let width, height: Int
  let colorSpaceName: String?
  let alphaInfo: CGImageAlphaInfo
  private let bytes: [UInt8]

  init(png: Data) throws {
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    #expect(CGImageSourceGetType(source) as String? == "public.png")
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let width = image.width
    let height = image.height
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
      let context = try #require(
        CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    self.width = width
    self.height = height
    colorSpaceName = image.colorSpace?.name as String?
    alphaInfo = image.alphaInfo
    self.bytes = bytes
  }

  func color(_ x: Int, _ y: Int) -> Color {
    let at = (y * width + x) * 4
    return Color(r: bytes[at], g: bytes[at + 1], b: bytes[at + 2])
  }

  func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }

  func expectQuarters(_ comment: Comment? = nil) {
    let left = width / 4
    let top = height / 4
    for (x, y, expected) in [
      (left, top, Color.red), (3 * left, top, .green), (3 * left, 3 * top, .blue),
      (left, 3 * top, .white),
    ] {
      // Exact up to colour management rounding.
      #expect(color(x, y).isClose(to: expected, within: 1), comment)
      #expect(alpha(x, y) == 255, comment)
    }
  }
}
#endif

final class TestFolder: Sendable {
  let url: URL

  init() throws {
    url = FileManager.default.temporaryDirectory
      .appendingPathComponent("CaptureTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  func file(_ name: String = "movie.mp4") -> URL { url.appendingPathComponent(name) }

  deinit { try? FileManager.default.removeItem(at: url) }
}
