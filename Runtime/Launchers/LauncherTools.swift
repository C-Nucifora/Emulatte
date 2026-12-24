import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Converts a PNG into the icon format a bundle uses.
enum LauncherIcon {
  static func icns(fromPNG data: Data) throws(AppLauncherError) -> Data {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) as String? == UTType.png.identifier,
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let space = CGColorSpace(name: CGColorSpace.sRGB)
    else { throw .invalidIcon }

    let variants = [16, 32, 128, 256, 512].flatMap { [(points: $0, scale: 1), ($0, 2)] }
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output, UTType.icns.identifier as CFString, variants.count, nil)
    else { throw .invalidIcon }

    for (points, scale) in variants {
      let side = points * scale
      guard
        let context = CGContext(
          data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw .invalidIcon }
      // Fits the image in the square without stretching it.
      let ratio = Double(side) / Double(max(image.width, image.height))
      let width = Double(image.width) * ratio
      let height = Double(image.height) * ratio
      context.interpolationQuality = .high
      context.draw(
        image,
        in: CGRect(
          x: (Double(side) - width) / 2, y: (Double(side) - height) / 2,
          width: width, height: height))
      guard let scaled = context.makeImage() else { throw .invalidIcon }
      let properties = [
        kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale,
      ]
      CGImageDestinationAddImage(destination, scaled, properties as CFDictionary)
    }
    guard CGImageDestinationFinalize(destination) else { throw .invalidIcon }
    return output as Data
  }
}

/// Runs the system's `codesign` directly, without a shell.
enum CodeSignature {
  static func signAdHoc(_ bundle: URL) throws {
    let signed = try run(["--force", "--sign", "-", "--timestamp=none", bundle.path])
    guard signed.succeeded else { throw AppLauncherError.signingFailed(signed.message) }
    let verified = try verify(bundle)
    guard verified.succeeded else { throw AppLauncherError.signingFailed(verified.message) }
  }

  static func verify(_ bundle: URL) throws -> (succeeded: Bool, message: String) {
    try run(["--verify", "--deep", "--strict", bundle.path])
  }

  private static func run(_ arguments: [String]) throws -> (succeeded: Bool, message: String) {
    let process = Process()
    let errors = Pipe()
    process.executableURL = URL(filePath: "/usr/bin/codesign")
    process.arguments = arguments
    // Keeps variables such as CODESIGN_ALLOCATE from changing what runs.
    process.environment = [:]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    try process.run()
    // Drained before waiting, so a long message cannot stall the child.
    let data = try errors.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    return (
      process.terminationReason == .exit && process.terminationStatus == 0,
      String(decoding: data, as: UTF8.self)
    )
  }
}

/// Why a launcher could not be made.
public enum AppLauncherError: LocalizedError, Equatable {
  case invalidPackage(String)
  case invalidActivity(String)
  /// Not a regular Mach-O file. A symbolic link is refused too.
  case invalidExecutable(URL)
  case invalidIcon
  /// A link, not a folder, or owned by another user.
  case unsafeDirectory(URL)
  /// Something this generator did not make is where the bundle belongs, or an
  /// earlier bundle has had files added to it. It is left untouched.
  case occupied(URL)
  case signingFailed(String)
  case system(String, Int32)

  public var errorDescription: String? {
    switch self {
    case .invalidPackage: "The Android package name is not valid."
    case .invalidActivity: "The Android activity name is not valid."
    case .invalidExecutable(let url): "\(url.path) is not a launcher program."
    case .invalidIcon: "The app icon is not a usable PNG image."
    case .unsafeDirectory(let url): "\(url.path) is not a folder that can safely hold launchers."
    case .occupied(let url): "\(url.path) holds files that are not part of this launcher."
    case .signingFailed(let message): "The launcher could not be signed. \(message)"
    case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
    }
  }
}
