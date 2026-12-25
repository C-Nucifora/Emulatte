#if canImport(AppKit)
  import AppKit
  import CoreVideo
  import IOSurface
#else
  import Foundation
#endif
import Testing

@testable import WindowCapture

@Suite("Screenshots")
struct ScreenshotTests {
  #if canImport(AppKit)
    private let pixels = Pixels.quarters(width: 64, height: 48)
  #endif
  private let utc = TimeZone(identifier: "UTC")!
  // 2026-03-01 14:05:09 UTC
  private let date = Date(timeIntervalSince1970: 1_772_373_909)

  #if canImport(AppKit)
  @Test func encodesPaddedRowsAsAnOpaqueSRGBImage() throws {
    let picture = try Picture(png: try pixels.withFrame(Screenshot.pngData))
    #expect(picture.width == 64)
    #expect(picture.height == 48)
    #expect(picture.colorSpaceName == CGColorSpace.sRGB as String)
    #expect([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(picture.alphaInfo))
    picture.expectQuarters()
  }

  @Test func readsASurfaceInPlace() throws {
    let frame = try CaptureFrame(surface: pixels.surface())
    try Picture(png: Screenshot.pngData(frame)).expectQuarters()
  }

  @Test func readsAPixelBuffer() throws {
    let frame = try CaptureFrame(pixelBuffer: pixels.pixelBuffer())
    try Picture(png: Screenshot.pngData(frame)).expectQuarters()
  }

  @Test func refusesFramesItCannotRead() throws {
    let byte = [UInt8](repeating: 0, count: 16)
    byte.withUnsafeBytes { buffer in
      for (width, height, stride) in [
        (0, 1, 4), (1, 0, 4), (2, 1, 4), (16385, 1, 65540), (Int.max, 2, 4),
      ] {
        #expect(throws: CaptureError.invalidFrame) {
          try CaptureFrame(
            pixels: buffer.baseAddress!, width: width, height: height, bytesPerRow: stride)
        }
      }
    }
    let wrongFormat = try #require(
      IOSurface(properties: [
        .width: 4, .height: 4, .bytesPerElement: 4,
        .pixelFormat: kCVPixelFormatType_32RGBA,
      ]))
    #expect(throws: CaptureError.invalidFrame) { try CaptureFrame(surface: wrongFormat) }
  }

  @Test @MainActor func putsAPNGOnThePasteboard() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    pasteboard.setString("earlier", forType: .string)
    try pixels.withFrame { try Screenshot.copy($0, to: pasteboard) }
    #expect(pasteboard.string(forType: .string) == nil)
    try Picture(png: try #require(pasteboard.data(forType: .png))).expectQuarters()
  }

  @Test func savesUnderANewNameEachTime() throws {
    let folder = try TestFolder()
    let saved = try (0..<3).map { _ in
      try pixels.withFrame {
        try Screenshot.save($0, to: folder.url, appName: "Maps", date: date, timeZone: utc)
      }
    }
    #expect(
      saved.map(\.lastPathComponent) == [
        "Maps Screenshot 2026-03-01 at 14.05.09.png",
        "Maps Screenshot 2026-03-01 at 14.05.09 (2).png",
        "Maps Screenshot 2026-03-01 at 14.05.09 (3).png",
      ])
    for url in saved { try Picture(png: Data(contentsOf: url)).expectQuarters() }
  }

  @Test func reportsAMissingFolder() throws {
    let folder = try TestFolder()
    #expect(throws: (any Error).self) {
      try pixels.withFrame {
        try Screenshot.save($0, to: folder.file("missing"), appName: "Maps")
      }
    }
  }

  #endif

  @Test func keepsAppNamesUsableAsFileNames() {
    func name(_ app: String) -> String {
      CaptureName.screenshot(appName: app, date: date, timeZone: utc)
    }
    let stamp = "Screenshot 2026-03-01 at 14.05.09"
    #expect(name("AC/DC: Live") == "AC-DC- Live \(stamp)")
    #expect(name(" ..hidden\nname ") == "hidden-name \(stamp)")
    #expect(name("") == stamp)
    #expect(name("...") == stamp)
    let long = name(String(repeating: "é", count: 500))
    #expect(long.utf8.count < 240)
    #expect(long.hasSuffix(stamp))
  }

  @Test func namesRecordingsWithoutReusingAFile() throws {
    let folder = try TestFolder()
    let first = CaptureName.recordingURL(
      in: folder.url, appName: "Maps", date: date, timeZone: utc)
    #expect(first.lastPathComponent == "Maps Screen Recording 2026-03-01 at 14.05.09.mp4")
    try Data().write(to: first)
    let second = CaptureName.recordingURL(
      in: folder.url, appName: "Maps", date: date, timeZone: utc)
    #expect(second.lastPathComponent == "Maps Screen Recording 2026-03-01 at 14.05.09 (2).mp4")
  }
}
