import Foundation
#if canImport(ImageIO)
  import CoreGraphics
  import ImageIO
#endif

/// ImageIO also reads PDF, TIFF, camera raw and other formats that Android icons never use.
/// Check the type and size before it sees an icon from a package.
public enum IconImage {
  private static let types: Set<String> = ["public.png", "public.jpeg", "org.webmproject.webp"]

  /// True if the data starts like a PNG, JPEG or WebP file, whatever its name says.
  public static func isSupported(_ data: Data) -> Bool {
    let bytes = [UInt8](data.prefix(12))
    return bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      || bytes.starts(with: [0xFF, 0xD8, 0xFF])
      || (bytes.starts(with: Array("RIFF".utf8)) && bytes.dropFirst(8).elementsEqual("WEBP".utf8))
  }

  #if canImport(ImageIO)
    public static func decode(_ data: Data) -> CGImage? {
      guard isSupported(data), let source = CGImageSourceCreateWithData(data as CFData, nil),
        let type = CGImageSourceGetType(source) as String?, types.contains(type),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        (1...PackageLimits.iconSide).contains(width), (1...PackageLimits.iconSide).contains(height)
      else { return nil }
      return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
  #endif
}
