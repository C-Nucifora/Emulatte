import Foundation

/// What one dropped package may use while the app inspects it. DEFLATE can expand 1,032 to 1, so
/// a small file can otherwise ask for more memory or disk than the Mac has. Installing streams
/// the APKs and is not subject to these limits.
enum PackageLimits {
  /// AndroidManifest.xml of one APK. Large real ones are under 2 MiB.
  static let manifestBytes: UInt64 = 8 << 20
  /// resources.arsc of one APK.
  static let resourceTableBytes: UInt64 = 128 << 20
  /// manifest.json and toc.pb, which describe a bundle.
  static let metadataBytes: UInt64 = 8 << 20
  /// One icon image or drawable.
  static let iconBytes: UInt64 = 8 << 20
  /// Width and height of an icon in pixels. Its bitmap then needs at most 64 MiB.
  static let iconSide = 4096

  /// References followed from one resource to the next. Android stops at the same number.
  static let referenceHops = 20

  // The rest add up over the package, including every APK inside a bundle.

  /// Entries expanded into memory. Leaves room for two of the largest resource tables.
  static let memoryBytes: UInt64 = 256 << 20
  /// ZIP central directories. Enough for about 600,000 files with typical paths.
  static let directoryBytes: UInt64 = 64 << 20
  /// APKs opened inside a bundle, after bundletool's table has picked a variant.
  static let nestedArchives = 1024
  /// Game data files in an XAPK. Android's own expansion format has two. Each one is a separate
  /// transfer, and the guest lists all of them in one reply.
  static let expansionFiles = 1024
  /// Text decoded from string pools. A pool can point many strings at the same bytes, so this
  /// can exceed the size of the file. Without overlaps, it cannot.
  static let stringBytes = 32 << 20
  /// XML elements plus attributes.
  static let xmlNodes = 1_000_000
  /// Type chunks in resource tables. The most seen in one real table is 444. A table within its
  /// size limit can hold millions, and each lookup of a label or icon scans them.
  static let typeChunks = 1 << 14

  /// Compressed APKs in a bundle are unpacked to a temporary file. Installing them needs the same
  /// space again in Android's disk, so a package that needs over half would not fit anyway.
  static func extractionBytes(free: UInt64) -> UInt64 { free / 2 }
}
