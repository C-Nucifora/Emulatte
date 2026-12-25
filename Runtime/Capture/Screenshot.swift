import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// PNG screenshots of one frame, tagged sRGB. The fourth byte of each pixel is
/// skipped, so the PNG is opaque and stores no alpha channel.
///
/// Encoding runs on the calling thread and reads the frame in place.
public enum Screenshot {
  public static func pngData(_ frame: CaptureFrame) throws -> Data {
    try frame.withPixels { pixels, bytesPerRow in
      guard
        let space = CGColorSpace(name: CGColorSpace.sRGB),
        let provider = CGDataProvider(
          dataInfo: nil, data: pixels, size: bytesPerRow * frame.height,
          releaseData: { _, _, _ in }),
        let image = CGImage(
          width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
          bytesPerRow: bytesPerRow, space: space,
          bitmapInfo: CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
              | CGBitmapInfo.byteOrder32Little.rawValue),
          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
      else { throw CaptureError.imageEncodingFailed }

      let data = NSMutableData()
      guard
        let destination = CGImageDestinationCreateWithData(
          data, UTType.png.identifier as CFString, 1, nil)
      else { throw CaptureError.imageEncodingFailed }
      CGImageDestinationAddImage(destination, image, nil)
      guard CGImageDestinationFinalize(destination) else { throw CaptureError.imageEncodingFailed }
      return data as Data
    }
  }

  /// Replaces the pasteboard's contents unless they changed during encoding.
  public static func copy(_ frame: CaptureFrame, to pasteboard: NSPasteboard = .general) throws {
    let count = pasteboard.changeCount
    let data = try pngData(frame)
    guard pasteboard.changeCount == count else { return }
    pasteboard.clearContents()
    guard pasteboard.setData(data, forType: .png) else { throw CaptureError.pasteboardRejected }
  }

  /// Writes the screenshot into `folder` under a new name and returns its URL.
  /// An existing file is never replaced.
  @discardableResult
  public static func save(
    _ frame: CaptureFrame, to folder: URL, appName: String, date: Date = Date(),
    timeZone: TimeZone = .current
  ) throws -> URL {
    let data = try pngData(frame)
    let name = CaptureName.screenshot(appName: appName, date: date, timeZone: timeZone)
    var number = 1
    while true {
      let url = CaptureName.candidate(in: folder, name: name, extension: "png", number: number)
      do {
        try data.write(to: url, options: .withoutOverwriting)
        return url
      } catch CocoaError.fileWriteFileExists {
        number += 1
      }
    }
  }
}
