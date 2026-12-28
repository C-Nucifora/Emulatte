// Adapted from Avo by the Avo contributors, Apache-2.0.
// Modified for APKInspector. See ThirdParty/AvoPackages for source and changes.

import Foundation
import RecordIO

public enum PackageFormat: String, Sendable, Codable {
  /// A standalone APK or loose APKs selected together.
  case apk
  /// APKPure bundle: manifest.json, split APKs and optional OBB expansions.
  case xapk
  /// APKMirror bundle: info.json and split APKs.
  case apkm
  /// SAI or bundletool split set.
  case apks
}

public struct APKPart: Sendable, Hashable, Codable {
  /// Path inside the bundle, or nil for an APK on disk.
  public let entryPath: String?
  /// The manifest split name, or nil for the base APK.
  public let splitName: String?
  public let size: UInt64

  /// File name used for `pm install-write`.
  public var installName: String {
    if let splitName { return "split_\(splitName).apk" }
    return "base.apk"
  }
}

public struct OBBFile: Sendable, Hashable, Codable {
  public let entryPath: String
  /// Destination relative to /sdcard, e.g. `Android/obb/<pkg>/main.12.<pkg>.obb`.
  public let destination: String
  public var name: String { String(destination.split(separator: "/").last ?? "") }
  public let size: UInt64
}

public enum IconLayer: Sendable, Equatable {
  /// ARGB color.
  case color(UInt32)
  /// PNG, WebP or JPEG bytes.
  case bitmap(Data)
  /// Binary VectorDrawable XML.
  case vector(Data)
}

public enum PackageIcon: Sendable, Equatable {
  case bitmap(Data)
  case adaptive(background: IconLayer?, foreground: IconLayer?, monochrome: IconLayer?)
}

// Matches MAX_PACKAGE_NAME_LENGTH in the guest's Arguments.java.
private let guestPackageNameLimit = 223
private let installFileNameLimit = 255

public enum CompatibilityIssue: Sendable, Equatable, Codable {
  case packageNameTooLong
  case splitNameTooLong
  case missingRequiredSplits
  /// The guest cannot run any of the available native code.
  case noArm64Code(abis: [String])
  /// Needs a newer Android than the image provides.
  case requiresNewerAndroid(minSdk: Int, available: Int)
  /// Android refuses packages that target an obsolete API, including updates.
  case targetTooOld(target: Int, minimum: Int)
  /// Packs that need a download service or a device-specific choice the installer cannot make.
  case unsupportedAssetPacks(names: [String])

  public var isBlocking: Bool { true }

  public var message: String {
    switch self {
    case .packageNameTooLong:
      "This package name is too long to install. Android accepts up to \(guestPackageNameLimit) characters."
    case .splitNameTooLong:
      "A split APK name is too long to install. Android limits the full file name to \(installFileNameLimit) bytes."
    case .missingRequiredSplits:
      "This app requires split APKs. Select the base APK and all matching splits together."
    case .noArm64Code(let abis):
      "The app includes native code for \(abis.joined(separator: ", ")). The guest requires arm64-v8a."
    case .requiresNewerAndroid(let minSdk, let available):
      "This app needs Android API \(minSdk). The guest provides API \(available)."
    case .targetTooOld(let target, let minimum):
      if target <= 1 {
        "This app has no supported target API. Choose a version that targets Android API \(minimum) or later."
      } else {
        "This app targets Android API \(target). Choose a version that targets Android API \(minimum) or later."
      }
    case .unsupportedAssetPacks(let names):
      "The app has asset packs that cannot be installed from this file: \(names.joined(separator: ", ")). Choose a build with compatible install-time packs."
    }
  }
}

public struct PackageSummary: Sendable {
  public let format: PackageFormat
  public let packageName: String
  public let label: String
  public let versionName: String?
  public let versionCode: Int64
  public let minSdk: Int?
  public let targetSdk: Int?
  /// Android derives a missing target from the base alone, before considering split minimums.
  fileprivate let effectiveTargetSdk: Int
  public let permissions: [String]
  public let icon: PackageIcon?
  /// APKs that will be installed, base first.
  public let parts: [APKPart]
  /// Split IDs omitted from the selected variant and its asset packs.
  public let skippedSplits: [String]
  public let obbFiles: [OBBFile]
  /// Archive entries that look like app data and will not be installed.
  public let leftOut: [String]
  public let nativeABIs: [String]
  public let compatibility: [CompatibilityIssue]

  public let installBytes: UInt64
  public let obbBytes: UInt64
  public var hasLooseExpansions: Bool { format == .apk && !obbFiles.isEmpty }

  /// Shown where the user decides to install.
  public var gameDataNotice: String? {
    guard !obbFiles.isEmpty, !hasLooseExpansions else { return nil }
    return "No signature covers the game data, so Android cannot tell if someone changed it."
  }

  /// Shown before the install and with its result.
  public var leftOutNotice: String? {
    guard !leftOut.isEmpty else { return nil }
    var names = leftOut.prefix(3).joined(separator: ", ")
    if leftOut.count > 3 { names += " and \(leftOut.count - 3) more" }
    let files = leftOut.count == 1 ? "this file" : "these files"
    return "Emulatte does not install \(files) from the archive: \(names)."
  }

  public var isInstallable: Bool { !hasLooseExpansions && !compatibility.contains { $0.isBlocking } }

  /// Recheck the guest's API level without losing issues found during inspection.
  public func compatibility(forSDK sdk: Int) -> [CompatibilityIssue] {
    Self.compatibility(
      forSDK: sdk, minSdk: minSdk, target: effectiveTargetSdk, preserving: compatibility)
  }

  fileprivate static func compatibility(
    forSDK sdk: Int, minSdk: Int?, target: Int, preserving issues: [CompatibilityIssue]
  )
    -> [CompatibilityIssue]
  {
    var result = issues.filter {
      switch $0 {
      case .requiresNewerAndroid, .targetTooOld: false
      default: true
      }
    }
    if let minSdk, minSdk > sdk {
      result.append(.requiresNewerAndroid(minSdk: minSdk, available: sdk))
    }
    // PackageManagerService on our API 37 image accepts targets 24 and 25.
    if sdk == 37 && target < 24 {
      result.append(.targetTooOld(target: target, minimum: 24))
    }
    return result
  }
}

/// Keeps the original files open so each selected APK can be streamed after inspection.
public final class PackageArchive: Sendable {
  public static let guestSDK = 37
  public static let supportedABIs: Set<String> = ["arm64-v8a"]
  private static let knownABIs = [
    "arm64-v8a", "armeabi-v7a", "armeabi", "x86", "x86_64", "riscv64", "mips", "mips64",
  ]

  public let url: URL
  public let summary: PackageSummary
  /// Reuse the open file with a fresh inspection budget when the guest changes.
  package let selectVariant: (@Sendable (Int) throws -> PackageArchive)?
  private let sources: [APKPart: ZipArchive]
  private let expansionSources: [OBBFile: ZipArchive]

  public convenience init(
    url: URL, guestSDK: Int = PackageArchive.guestSDK,
    languages: [String] = Locale.preferredLanguages
  ) throws {
    try self.init(url: url, input: Input(url), guestSDK: guestSDK, languages: languages)
  }

  convenience init(url: URL, guestSDK: Int, languages: [String], target: BundleTarget) throws {
    try self.init(
      url: url, input: Input(url), guestSDK: guestSDK, languages: languages, target: target)
  }

  private enum Input {
    case apk(ParsedAPK)
    case bundle(ZipArchive)

    init(_ url: URL) throws {
      let archive: ZipArchive
      do {
        archive = try ZipArchive(url: url)
      } catch PackageError.notAZipArchive {
        throw PackageError.unknownFormat
      }
      if archive.entry("AndroidManifest.xml") != nil {
        self = .apk(try ParsedAPK(archive: archive))
      } else {
        self = .bundle(archive)
      }
    }
  }

  private init(
    url: URL, input: Input, splits: [ParsedAPK] = [], obb: [OBBFile] = [], guestSDK: Int,
    languages: [String] = Locale.preferredLanguages, target: BundleTarget = BundleTarget()
  ) throws {
    self.url = url
    switch input {
    case .apk(let base):
      selectVariant = nil
      guard base.part.splitName == nil else { throw PackageError.noBaseAPK }
      let selection = try Self.select(base: base, splits: splits)
      summary = try Self.summarize(
        format: .apk, base: base, selection: selection, obb: obb, leftOut: [], guestSDK: guestSDK,
        languages: languages)
      expansionSources = [:]
      sources = Dictionary(uniqueKeysWithValues: selection.apks.map { ($0.part, $0.archive) })
    case .bundle(let outer):
      summary = try Self.inspectBundle(
        outer, url: url, guestSDK: guestSDK, languages: languages, target: target)
      if outer.entry("toc.pb") != nil, let file = outer.source as? FileSource {
        selectVariant = { sdk in
          try file.checkUnchanged()
          return try PackageArchive(
            url: url, input: .bundle(ZipArchive(source: file)), guestSDK: sdk,
            languages: languages, target: target)
        }
      } else {
        selectVariant = nil
      }
      sources = Dictionary(uniqueKeysWithValues: summary.parts.map { ($0, outer) })
      expansionSources = Dictionary(uniqueKeysWithValues: summary.obbFiles.map { ($0, outer) })
    }
  }

  /// A group occupies its first selection's position and uses the base APK's URL.
  /// Bundles and independent bases keep their own results. Loose parts stream base first,
  /// followed by splits in selection order.
  public static func inspectBatch(_ urls: [URL], guestSDK: Int = PackageArchive.guestSDK)
    -> [(url: URL, result: Result<PackageArchive, Error>)]
  {
    var packages: [String: [(index: Int, apk: ParsedAPK)]] = [:]
    var results: [Int: (url: URL, result: Result<PackageArchive, Error>)] = [:]
    var expansions: [URL: [Int]] = [:]
    for (index, url) in urls.enumerated() {
      do {
        if url.pathExtension.lowercased() == "obb" {
          expansions[url.deletingLastPathComponent(), default: []].append(index)
          results[index] = (url, .failure(PackageError.noBaseAPK))
          continue
        }
        let input = try Input(url)
        if case .apk(let apk) = input {
          packages[apk.packageName, default: []].append((index, apk))
        } else {
          results[index] = (
            url, .success(try PackageArchive(url: url, input: input, guestSDK: guestSDK))
          )
        }
      } catch {
        results[index] = (url, .failure(error))
      }
    }

    func loose(_ base: ParsedAPK, at url: URL, splits: [ParsedAPK] = []) throws -> PackageArchive {
      let suffix = "\(base.versionCode ?? 0).\(base.packageName).obb"
      var obb: [OBBFile] = []
      for index in expansions[url.deletingLastPathComponent()] ?? [] {
        let name = urls[index].lastPathComponent
        guard name == "main.\(suffix)" || name == "patch.\(suffix)" else { continue }
        obb.append(
          OBBFile(
            entryPath: name, destination: "Android/obb/\(base.packageName)/\(name)",
            size: try FileSource(url: urls[index]).size))
        results[index] = nil
      }
      return try PackageArchive(
        url: url, input: .apk(base), splits: splits, obb: obb, guestSDK: guestSDK)
    }

    for files in packages.values {
      let bases = files.filter { $0.apk.part.splitName == nil }
      // Some configuration APKs omit versionCode. Never infer it across releases.
      // Multiple bases for the same release must also fail together on an unversioned split.
      let versions = Set(files.compactMap { $0.apk.versionCode })
      let inferred =
        versions.count == 1 && bases.allSatisfy({ $0.apk.versionCode != nil })
        ? versions.first : nil
      let groups = Dictionary(grouping: files) { $0.apk.versionCode ?? inferred }
      // A base and a split from different releases must not silently become a standalone install.
      let hasOrphan = groups.values.contains { group in
        group.allSatisfy { $0.apk.part.splitName != nil }
      }
      for (version, group) in groups {
        let splits = group.compactMap { $0.apk.part.splitName == nil ? nil : $0.apk }
        if splits.isEmpty && !hasOrphan {
          for file in group {
            let url = urls[file.index]
            let result = Result { try loose(file.apk, at: url) }
            results[file.index] = (url, result)
          }
          continue
        }
        let matching = group.filter { $0.apk.part.splitName == nil }
        guard version != nil, !splits.isEmpty, matching.count == 1, let base = matching.first,
          let first = group.first
        else {
          let error: PackageError
          if bases.isEmpty {
            error = .noBaseAPK
          } else if matching.count > 1 {
            error = .malformed("Select just one base APK for this package and version.")
          } else {
            error = .malformed("Select a base APK and splits from the same version of this app.")
          }
          for file in group { results[file.index] = (urls[file.index], .failure(error)) }
          continue
        }
        let url = urls[base.index]
        let result = Result { try loose(base.apk, at: url, splits: splits) }
        results[first.index] = (url, result)
      }
    }
    return urls.indices.compactMap { results[$0] }
  }

  /// Pass a part from summary.parts. Discard partial output if streaming throws.
  public func stream(_ part: APKPart, _ body: (Data) throws -> Void) throws {
    guard let archive = sources[part] else { throw PackageError.unselectedPart }
    let file = archive.source as? FileSource
    try file?.checkUnchanged()
    // Android can commit as soon as it has the last byte. Finish validation first.
    var remaining = part.size
    var last: Data?
    func emit(_ chunk: Data) throws {
      guard chunk.count <= remaining else { throw PackageError.malformed("APK size changed.") }
      remaining -= UInt64(chunk.count)
      if remaining == 0 { last = chunk } else { try body(chunk) }
    }
    if let path = part.entryPath {
      guard let entry = archive.entry(path) else { throw PackageError.missingEntry(path) }
      try archive.stream(entry, emit)
    } else {
      try archive.copy(from: 0, count: part.size, emit)
    }
    guard let last else { throw PackageError.malformed("An APK ended early.") }
    try file?.checkUnchanged()
    try body(last)
  }

  /// The guest client holds the last chunk until the checksum and file checks pass.
  public func stream(_ file: OBBFile, _ body: (Data) throws -> Void) throws {
    guard let archive = expansionSources[file], let entry = archive.entry(file.entryPath) else {
      throw PackageError.malformed("This expansion is outside the selected XAPK.")
    }
    let source = archive.source as? FileSource
    try source?.checkUnchanged()
    try archive.stream(entry, body)
    try source?.checkUnchanged()
  }

  private struct ParsedAPK {
    let archive: ZipArchive
    let part: APKPart
    let manifest: BinaryXMLElement
    let packageName: String
    let versionCode: Int64?
    let minSdk: Int?
    let targetSdk: Int?
    let abis: Set<String>

    init(archive: ZipArchive, entry: ZipEntry? = nil) throws {
      self.archive = archive
      let root = try BinaryXML.parse(
        archive.data(at: "AndroidManifest.xml", limit: PackageLimits.manifestBytes),
        budget: archive.budget)
      guard root.name == "manifest", case .string(let name)? = root.attribute("package"),
        Self.validPackageName(name)
      else {
        throw PackageError.malformed("Invalid package name or manifest root.")
      }
      manifest = root
      packageName = name
      let split = root.attribute("split")
      if let split {
        guard case .string(let value) = split, Self.validSplitName(value) else {
          throw PackageError.malformed("Invalid split name.")
        }
      }
      part = APKPart(
        entryPath: entry?.path, splitName: split?.stringValue, size: archive.source.size)

      let low = try Self.number(root.attribute("versionCode", id: AndroidAttribute.versionCode))
      let high = try Self.number(
        root.attribute("versionCodeMajor", id: AndroidAttribute.versionCodeMajor))
      versionCode = low == nil && high == nil ? nil : (Int64(high ?? 0) << 32) | Int64(low ?? 0)
      // Android applies every uses-sdk element in turn, so the last one stands.
      let sdk = root.children.last { $0.name == "uses-sdk" }
      minSdk = try Self.number(sdk?.attribute("minSdkVersion", id: AndroidAttribute.minSdkVersion))
      targetSdk = try Self.number(
        sdk?.attribute("targetSdkVersion", id: AndroidAttribute.targetSdkVersion))
      abis = Set(archive.entries.lazy.compactMap(Self.nativeABI))
    }

    private static let nativeFileNameBytes = Set(
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+,-.=_".utf8)

    private static func nativeABI(_ entry: ZipEntry) -> String? {
      let path = entry.path.utf8
      guard path.starts(with: "lib/".utf8), !entry.isDirectory else { return nil }
      let parts = path.split(separator: UInt8(ascii: "/"), maxSplits: 3)
      guard parts.count == 3 else { return nil }
      // Keep counting all .so files. Android 17 also counts executables such as lib/x86/ffmpeg.
      // ValidLibraryPathLastSlash requires at least 14 bytes, and NativeLibraryHelper reads
      // the whole path plus its terminator into a PATH_MAX buffer.
      // https://android.googlesource.com/platform/frameworks/base/+/008444ab4b0b846a884dcbe6de97d8d5cd4e7451/libs/androidfw/ApkParsing.cpp#36
      if !entry.path.hasSuffix(".so") {
        guard (14..<4096).contains(path.count),
          parts[2].allSatisfy(nativeFileNameBytes.contains)
        else { return nil }
      }
      return String(decoding: parts[1], as: UTF8.self)
    }

    private static func number(_ value: ResourceValue?) throws -> Int? {
      guard let value else { return nil }
      guard let number = value.intValue, number >= 0, number <= Int32.max else {
        throw PackageError.malformed("Invalid version or SDK value in AndroidManifest.xml.")
      }
      return Int(number)
    }

    // Inspect names up to 255 ASCII bytes. Report the shorter install limit separately.
    private static func validPackageName(_ name: String) -> Bool {
      name.utf8.count <= 255 && name.utf8.allSatisfy { $0 < 128 }
        && name.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+/#) != nil
    }

    private static func validSplitName(_ name: String) -> Bool {
      name.wholeMatch(of: #/[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*/#) != nil
    }

    /// A feature can itself be named "config.x86". Only filter configuration APKs.
    func configuration(for split: String) throws -> (module: String, abi: String?)? {
      let target = manifest.attribute("configForSplit")
      if try manifest.flag("isFeatureSplit", id: AndroidAttribute.isFeatureSplit) {
        guard target == nil else {
          throw PackageError.malformed("Feature \(split) is also a configuration APK.")
        }
        return nil
      }
      let inferred = PackageArchive.module(of: split)
      let module: String
      if let target {
        guard case .string(let name) = target, name.isEmpty || Self.validSplitName(name),
          inferred.isEmpty || inferred == split || inferred == name
        else { throw PackageError.malformed("Invalid configuration target for \(split).") }
        module = name
      } else {
        guard inferred != split else { return nil }
        module = inferred
      }
      let abi = PackageArchive.abiOfConfigSplit(split)
      if let abi, !abis.isEmpty, abis != [abi] {
        throw PackageError.malformed("The native libraries in \(split) disagree with its ABI.")
      }
      if abi != nil || (versionCode == nil && part.entryPath == nil) {
        let hasCode = try manifest.first("application")?.flag(
          "hasCode", id: AndroidAttribute.hasCode)
        guard hasCode != true, archive.entry("classes.dex") == nil else {
          throw PackageError.malformed(
            "Configuration split \(split) also contains application code.")
        }
      }
      return (module, abi)
    }
  }

  private struct XAPKManifest: Decodable {
    struct Split: Decodable { let file: String }
    struct Expansion: Decodable {
      let file: String
      let installPath: String?

      enum CodingKeys: String, CodingKey {
        case file
        case installPath = "install_path"
      }
    }
    let packageName: String?
    let splitAPKs: [Split]?
    let expansions: [Expansion]?

    enum CodingKeys: String, CodingKey {
      case packageName = "package_name"
      case splitAPKs = "split_apks"
      case expansions
    }
  }

  private static func inspectBundle(
    _ outer: ZipArchive, url: URL, guestSDK: Int, languages: [String], target: BundleTarget
  ) throws
    -> PackageSummary
  {
    let format: PackageFormat
    let xapk: XAPKManifest?
    if let entry = outer.entry("manifest.json") {
      format = .xapk
      let data = try outer.data(of: entry, limit: PackageLimits.metadataBytes)
      guard let manifest = try? CheckedJSON(data, bytes: Int(PackageLimits.metadataBytes), acceptsUTF8BOM: true)
        .decode(XAPKManifest.self)
      else {
        throw PackageError.malformed("Invalid XAPK manifest.")
      }
      xapk = manifest
    } else {
      xapk = nil
      if outer.entry("info.json") != nil || url.pathExtension.lowercased() == "apkm" {
        format = .apkm
      } else {
        format = url.pathExtension.lowercased() == "xapk" ? .xapk : .apks
      }
    }

    var candidates = outer.entries.filter { $0.path.lowercased().hasSuffix(".apk") }
    guard !candidates.isEmpty else { throw PackageError.unknownFormat }
    var packs: [AssetPack] = []
    var skipped: [String] = []
    if let declared = xapk?.splitAPKs, !declared.isEmpty {
      candidates = try declared.map { item in
        guard item.file.lowercased().hasSuffix(".apk"), let entry = outer.entry(item.file) else {
          throw PackageError.missingEntry(item.file)
        }
        return entry
      }
      // Each listing unpacks the APK again, up to the limit on nested archives.
      guard Set(candidates.map(\.path)).count == candidates.count else {
        throw PackageError.malformed("The XAPK manifest lists an APK twice.")
      }
    } else {
      let table = try outer.entry("toc.pb").map {
        try ProtoMessage([UInt8](outer.data(of: $0, limit: PackageLimits.metadataBytes)))
      }
      packs = try assetPacks(in: outer, table: table)
      candidates.removeAll { $0.path.hasPrefix(assetSlicePrefix) }
      if candidates.contains(where: { $0.path.hasPrefix("splits/") || $0.path == "base.apk" }) {
        // Bundletool can also include independent standalone and instant alternatives.
        candidates.removeAll {
          $0.path == "universal.apk" || $0.path.hasPrefix("standalones/")
            || $0.path.hasPrefix("instant/")
        }
        if candidates.contains(where: { $0.path.hasPrefix("splits/") }),
          candidates.contains(where: { !$0.path.hasPrefix("splits/") })
        {
          throw PackageError.malformed(
            "Multiple APK variants are unsupported. Choose one split set.")
        }
      }
      if let table, candidates.allSatisfy({ $0.path.hasPrefix("splits/") }) {
        try BundleTarget.selectVariant(
          table, candidates: &candidates, sdk: guestSDK, languages: languages, skipped: &skipped)
      }
      // Standalone and universal APKs can already contain the install-time packs.
      guard packs.isEmpty || candidates.allSatisfy({ $0.path.hasPrefix("splits/") }) else {
        throw PackageError.malformed("Asset packs need the matching APKs from splits/.")
      }
    }

    var base: ParsedAPK?
    var splits: [ParsedAPK] = []
    for entry in candidates {
      let apk = try ParsedAPK(archive: outer.nestedArchive(entry), entry: entry)
      if apk.part.splitName != nil {
        splits.append(apk)
      } else {
        guard base == nil else {
          throw PackageError.malformed(
            "The bundle contains multiple base APKs. Choose a single APK variant.")
        }
        base = apk
      }
    }
    guard let base else { throw PackageError.noBaseAPK }
    if let package = xapk?.packageName, package != base.packageName {
      throw PackageError.malformed("The XAPK manifest names a different package from the base APK.")
    }
    var unsupportedPacks: [String] = []
    let codeSplits = splits.count
    for pack in packs {
      if let parts = try pack.installable(from: outer, base: base, target: target) {
        splits.append(contentsOf: parts)
        let selected = Set(parts.compactMap(\.part.splitName))
        skipped += try pack.splitIDs.filter { !selected.contains($0) }
      } else {
        unsupportedPacks.append(pack.name)
        skipped += try pack.splitIDs
      }
    }
    splits.sort { ($0.part.splitName ?? "") < ($1.part.splitName ?? "") }
    let selection = try select(
      base: base, splits: splits, assetPacks: splits.count - codeSplits, skipped: skipped.sorted(),
      issues: unsupportedPacks.isEmpty
        ? [] : [.unsupportedAssetPacks(names: unsupportedPacks.sorted())])
    let obb =
      format == .xapk ? try obbFiles(in: outer, package: base.packageName, manifest: xapk) : []
    let used = Set(obb.map(\.entryPath))
    let leftOut = outer.entries.filter { entry in
      let path = entry.path.lowercased()
      return !entry.isDirectory && !used.contains(entry.path)
        && (path.hasPrefix("android/") || path.hasSuffix(".obb"))
    }
    return try summarize(
      format: format, base: base, selection: selection, obb: obb, leftOut: leftOut.map(\.path),
      guestSDK: guestSDK, languages: languages)
  }

  // MARK: Asset packs

  private static let assetSlicePrefix = "asset-slices/"

  private struct AssetPack {
    let name: String
    /// Delivered with the app on every device, without country or device conditions.
    let isInstallTime: Bool
    let slices: [ZipEntry]
    let descriptions: [ProtoMessage]

    var splitIDs: [String] {
      get throws { try descriptions.compactMap { try $0.messages(7).first?.string(1) } }
    }

    func installable(from outer: ZipArchive, base: ParsedAPK, target: BundleTarget) throws
      -> [ParsedAPK]?
    {
      guard isInstallTime, !slices.isEmpty else { return nil }
      var indices = [0]
      if slices.count > 1 {
        let masters = try descriptions.indices.filter {
          try descriptions[$0].messages(7).first?.varint(2) == 1
        }
        guard masters.count == 1, let config = try target.assetConfiguration(descriptions)
        else { return nil }
        indices = [masters[0], config]
      }
      var parts: [ParsedAPK] = []
      for index in indices {
        let entry = slices[index]
        let apk = try ParsedAPK(archive: outer.nestedArchive(entry), entry: entry)
        let config = apk.manifest.attribute("configForSplit")
        if slices.count == 1, config?.stringValue == name { return nil }
        let splitID = try descriptions[index].messages(7).first?.string(1)
        let matchesPack = parts.isEmpty
          ? apk.part.splitName == name && config == nil
          : config?.stringValue == name && apk.part.splitName != nil && apk.part.splitName == splitID
        guard matchesPack, apk.packageName == base.packageName, apk.versionCode != nil,
          apk.versionCode == base.versionCode, apk.abis.isEmpty,
          apk.archive.entry("classes.dex") == nil
        else { throw PackageError.malformed("Asset pack \(name) does not match the base APK.") }
        parts.append(apk)
      }
      guard parts.count == 1 else { return parts }
      let apk = parts[0]
      // Bundletool adds this key to a pack's main APK after moving texture or device-specific
      // files into other slices. BinaryXML drops elements this deep, so search the raw strings.
      let manifest = try apk.archive.data(
        at: "AndroidManifest.xml", limit: PackageLimits.manifestBytes)
      let markers = [String.Encoding.utf8, .utf16LittleEndian].compactMap {
        "com.android.vending.splits.required".data(using: $0)
      }
      if markers.contains(where: { manifest.range(of: $0) != nil }) { return nil }
      return parts
    }
  }

  /// Bundletool's table of contents records every pack and how it is delivered. File names cannot
  /// show that a pack is missing, or that the app expects to download it.
  /// Field numbers are from commands.proto in bundletool 1.18.3:
  /// BuildApksResult.asset_slice_set = 3, AssetSliceSet.asset_module_metadata = 1 and
  /// apk_description = 2, AssetModuleMetadata.name = 1, delivery_type = 4 (INSTALL_TIME = 1) and
  /// targeting = 6, ApkDescription.path = 2.
  private static func assetPacks(in outer: ZipArchive, table: ProtoMessage?) throws -> [AssetPack] {
    let stored = Set(outer.entries.map(\.path).filter {
      $0.hasPrefix(assetSlicePrefix) && !$0.hasSuffix("/")
    })
    guard let table else {
      guard stored.isEmpty else { throw PackageError.missingEntry("toc.pb") }
      return []
    }
    let invalid = PackageError.malformed("Invalid asset packs in toc.pb.")
    var packs: [AssetPack] = []
    var names = Set<String>()
    var listed = Set<String>()
    for set in try table.messages(3) {
      let modules = try set.messages(1)
      guard modules.count == 1, let name = try modules[0].string(1), !name.isEmpty,
        names.insert(name).inserted
      else { throw invalid }
      let descriptions = try set.messages(2)
      let slices = try descriptions.map { description in
        guard let path = try description.string(2), path.hasPrefix(assetSlicePrefix),
          listed.insert(path).inserted
        else { throw invalid }
        guard let entry = outer.entry(path) else { throw PackageError.missingEntry(path) }
        return entry
      }
      let isInstallTime = modules[0].varint(4) == 1 && !modules[0].hasContent(6)
      packs.append(AssetPack(
        name: name, isInstallTime: isInstallTime, slices: slices, descriptions: descriptions))
    }
    guard stored.isSubset(of: listed) else {
      throw PackageError.malformed("The bundle has asset packs that toc.pb does not list.")
    }
    return packs
  }

  private struct Selection {
    let apks: [ParsedAPK]
    let skipped: [String]
    let abis: [String]
    let issues: [CompatibilityIssue]
  }

  private static func select(
    base: ParsedAPK, splits: [ParsedAPK], assetPacks: Int = 0, skipped omitted: [String] = [],
    issues known: [CompatibilityIssue] = []
  ) throws -> Selection {
    let manifest = base.manifest
    guard manifest.attribute("configForSplit") == nil,
      try !manifest.flag("isFeatureSplit", id: AndroidAttribute.isFeatureSplit)
    else { throw PackageError.malformed("A split APK is missing its split name.") }

    var selected = [base]
    var skipped = omitted
    var names = Set<String>()
    var features = Set<String>()
    var requiredFeatures = Set<String>()
    // A feature can be missing arm64 even when the base has a matching ABI.
    var byModule = ["": base.abis]
    var configurations: [String: Set<String>] = [:]
    for apk in splits {
      guard apk.packageName == base.packageName,
        apk.versionCode == nil || apk.versionCode == base.versionCode
      else {
        throw PackageError.malformed("All APKs must have the same package and version as the base.")
      }
      guard let split = apk.part.splitName, names.insert(split).inserted else {
        throw PackageError.malformed(
          "Duplicate APK split \(apk.part.installName). Choose a single APK variant.")
      }
      if let config = try apk.configuration(for: split) {
        if !config.module.isEmpty { requiredFeatures.insert(config.module) }
        byModule[config.module, default: []].formUnion(apk.abis)
        if let abi = config.abi {
          guard configurations[config.module, default: []].insert(abi).inserted else {
            throw PackageError.malformed(
              "Multiple \(abi) splits target the same module. Choose one APK variant.")
          }
          if !supportedABIs.contains(abi) {
            byModule[config.module, default: []].insert(abi)
            skipped.append(split)
            continue
          }
        }
      } else {
        guard apk.versionCode != nil || apk.part.entryPath != nil else {
          throw PackageError.malformed(
            "Feature \(split) has no version code to match against the base APK.")
        }
        features.insert(split)
        byModule[split, default: []].formUnion(apk.abis)
      }
      if apk.versionCode == nil, let version = base.versionCode, version != 0 {
        throw PackageError.malformed(
          "Android reads the missing version code of \(split) as 0. The base APK declares \(version).")
      }
      selected.append(apk)
    }

    var requiredTypes = Set<String>()
    var providedTypes = Set<String>()
    for apk in selected {
      requiredTypes.formUnion(
        try apk.manifest.types("requiredSplitTypes", id: AndroidAttribute.requiredSplitTypes))
      providedTypes.formUnion(try apk.manifest.types("splitTypes", id: AndroidAttribute.splitTypes))
      for child in apk.manifest.children where child.name == "uses-split" {
        guard case .string(let name)? = child.attribute("name", id: AndroidAttribute.name),
          !name.isEmpty
        else {
          throw PackageError.malformed("Invalid uses-split declaration.")
        }
        requiredFeatures.insert(name)
      }
    }
    var abis = Set<String>()
    var incompatible = Set<String>()
    for variants in byModule.values {
      abis.formUnion(variants)
      if variants.isDisjoint(with: supportedABIs) { incompatible.formUnion(variants) }
    }
    var issues = known
    if base.packageName.utf8.count > guestPackageNameLimit {
      issues.insert(.packageNameTooLong, at: 0)
    }
    // Android opens the selected parts under their generated names, including split_ and .apk.
    if selected.dropFirst().contains(where: { $0.part.installName.utf8.count > installFileNameLimit }) {
      issues.append(.splitNameTooLong)
    }
    if !incompatible.isEmpty { issues.append(.noArm64Code(abis: incompatible.sorted())) }
    let needsSplit = try manifest.flag("isSplitRequired", id: AndroidAttribute.isSplitRequired)
    // An asset pack never stands in for a missing ABI, density or feature split.
    if (needsSplit && selected.count == 1 + assetPacks)
      || !requiredTypes.isSubset(of: providedTypes)
      || !requiredFeatures.isSubset(of: features)
    {
      issues.append(.missingRequiredSplits)
    }
    return Selection(apks: selected, skipped: skipped, abis: abis.sorted(), issues: issues)
  }

  /// Android 17 treats these the same way. No other manifest tag requests a permission.
  private static let permissionTags: Set<String> = [
    "uses-permission", "uses-permission-sdk-23", "uses-permission-sdk-m",
  ]

  private static func summarize(
    format: PackageFormat, base: ParsedAPK, selection: Selection,
    obb: [OBBFile], leftOut: [String], guestSDK: Int, languages: [String]
  ) throws -> PackageSummary {
    let archives = selection.apks.map(\.archive)
    let resources = try Resources(archives: archives, guestSDK: guestSDK)
    let manifest = base.manifest
    let application = manifest.first("application")
    func text(_ value: ResourceValue?) -> String? {
      if case .reference(let id) = value { return resources.string(id, languages: languages) }
      return value?.stringValue
    }
    let label =
      text(application?.attribute("label", id: AndroidAttribute.label))
      ?? text(manifest.attribute("label", id: AndroidAttribute.label)) ?? base.packageName

    var permissions: [String] = []
    var seen = Set<String>()
    for apk in selection.apks {
      for child in apk.manifest.children where permissionTags.contains(child.name) {
        if let name = child.attribute("name", id: AndroidAttribute.name)?.stringValue,
          seen.insert(name).inserted
        {
          permissions.append(name)
        }
      }
    }
    let minSdk = selection.apks.compactMap(\.minSdk).max()
    let target = base.targetSdk ?? base.minSdk ?? (manifest.first("uses-sdk") == nil ? 0 : 1)
    let issues = PackageSummary.compatibility(
      forSDK: guestSDK, minSdk: minSdk, target: target, preserving: selection.issues)

    let iconValue = application?.attribute("icon", id: AndroidAttribute.icon)
    let icon = iconValue.flatMap { loadIcon($0, table: resources, archives: archives) }
    return PackageSummary(
      format: format, packageName: base.packageName, label: label,
      versionName: text(manifest.attribute("versionName", id: AndroidAttribute.versionName)),
      versionCode: base.versionCode ?? 0, minSdk: minSdk, targetSdk: base.targetSdk,
      effectiveTargetSdk: target,
      permissions: permissions, icon: icon, parts: selection.apks.map(\.part),
      skippedSplits: selection.skipped,
      obbFiles: obb, leftOut: leftOut, nativeABIs: selection.abis, compatibility: issues,
      installBytes: try total(selection.apks.map(\.part.size)), obbBytes: try total(obb.map(\.size))
    )
  }

  private static func total(_ sizes: [UInt64]) throws -> UInt64 {
    try sizes.reduce(0) { total, size in
      guard size <= UInt64.max - total else {
        throw PackageError.malformed("Invalid combined size.")
      }
      return total + size
    }
  }

  static func abiOfConfigSplit(_ split: String) -> String? {
    let components = split.split(separator: ".")
    guard components.count >= 2, components[components.count - 2] == "config",
      let qualifier = components.last
    else {
      return nil
    }
    return knownABIs.first {
      $0 == qualifier || $0.replacingOccurrences(of: "-", with: "_") == qualifier
    }
  }

  private static func module(of split: String) -> String {
    if let suffix = split.range(of: ".config.", options: .backwards) {
      return String(split[..<suffix.lowerBound])
    }
    if split.hasPrefix("config.") { return "" }
    return split
  }

  private static func obbFiles(in archive: ZipArchive, package: String, manifest: XAPKManifest?)
    throws -> [OBBFile]
  {
    // Android's shared storage ignores case, so a folder in another case is the same folder. Both
    // the folder and the extension get the spelling that Android and the guest service use.
    let folder = ["Android", "obb", package]
    let directory = folder.joined(separator: "/") + "/"
    var files: [OBBFile] = []
    var entries = Set<String>()
    var names = Set<String>()

    func append(_ entry: ZipEntry, destination: String) throws {
      let path = destination.split(separator: "/", omittingEmptySubsequences: false)
      guard !entry.isDirectory, ZipEntry.isSafePath(destination), path.count == folder.count + 1,
        zip(path, folder).allSatisfy({ $0.lowercased() == $1.lowercased() })
      else {
        throw PackageError.malformed("Game data must go directly in \(directory).")
      }
      guard let leaf = path.last, leaf.count > 4, leaf.lowercased().hasSuffix(".obb") else {
        throw PackageError.malformed("Game data needs a file name ending in .obb.")
      }
      let name = leaf.dropLast(4) + ".obb"
      guard name.utf8.count <= 255 else {
        throw PackageError.malformed("A game data file name exceeds 255 UTF-8 bytes.")
      }
      guard files.count < PackageLimits.expansionFiles else {
        throw PackageError.tooLargeToInspect(
          "It lists more than \(PackageLimits.expansionFiles) game data files.")
      }
      // Android's shared storage ignores case, so one of two such files would replace the other.
      let key = name.uppercased().lowercased()
      guard entries.insert(entry.path).inserted, names.insert(key).inserted else {
        throw PackageError.malformed("The XAPK lists a game data file twice.")
      }
      do {
        try archive.checkLocalHeader(of: entry)
      } catch PackageError.malformed {
        throw PackageError.malformed("The game data in this file is damaged.")
      }
      files.append(
        OBBFile(entryPath: entry.path, destination: directory + name, size: entry.uncompressedSize))
    }

    if let declared = manifest?.expansions, !declared.isEmpty {
      for expansion in declared {
        guard let entry = archive.entry(expansion.file) else {
          throw PackageError.missingEntry(expansion.file)
        }
        try append(entry, destination: expansion.installPath ?? expansion.file)
      }
    } else {
      // XAPK v1 uses the ZIP path as the destination.
      for entry in archive.entries {
        let path = entry.path.lowercased()
        guard path.hasPrefix("android/obb/"), path.hasSuffix(".obb") else { continue }
        try append(entry, destination: entry.path)
      }
    }
    return files
  }

  // MARK: Icons

  private static func loadIcon(_ value: ResourceValue, table: Resources, archives: [ZipArchive])
    -> PackageIcon?
  {
    guard case .reference(let id) = value, let resolved = table.drawable(id) else { return nil }
    if case .string(let path) = resolved {
      if path.hasSuffix(".xml"), let xml = file(path, in: archives) {
        if let root = try? BinaryXML.parse(xml.data, budget: xml.budget), root.name == "adaptive-icon" {
          func layer(_ name: String) -> IconLayer? {
            guard let element = root.first(name),
              let drawable = element.attribute("drawable", id: AndroidAttribute.drawable)
            else { return nil }
            return iconLayer(drawable, table: table, archives: archives)
          }
          let background = layer("background")
          let foreground = layer("foreground")
          if background != nil || foreground != nil {
            return .adaptive(
              background: background, foreground: foreground, monochrome: layer("monochrome"))
          }
        }
        // Not adaptive (or unreadable): fall back to the best bitmap.
        if let bitmap = table.drawable(id, adaptive: false), case .string(let bitmapPath) = bitmap,
          !bitmapPath.hasSuffix(".xml"), let data = iconData(bitmapPath, in: archives)
        {
          return .bitmap(data)
        }
        return nil
      }
      return iconData(path, in: archives).map(PackageIcon.bitmap)
    }
    return nil
  }

  private static func iconLayer(_ value: ResourceValue, table: Resources, archives: [ZipArchive])
    -> IconLayer?
  {
    switch value {
    case .color(let argb):
      return .color(argb)
    case .reference(let id):
      guard let resolved = table.drawable(id, adaptive: false) else { return nil }
      if case .color(let argb) = resolved { return .color(argb) }
      guard case .string(let path) = resolved else { return nil }
      if path.hasSuffix(".xml") { return file(path, in: archives).map { .vector($0.data) } }
      return iconData(path, in: archives).map(IconLayer.bitmap)
    default:
      return nil
    }
  }

  /// A file from the base APK or, for density splits, from any split.
  private static func file(_ path: String, in archives: [ZipArchive])
    -> (data: Data, budget: InspectionBudget)?
  {
    for archive in archives {
      if let entry = archive.entry(path),
        let data = try? archive.data(of: entry, limit: PackageLimits.iconBytes)
      {
        return (data, archive.budget)
      }
    }
    return nil
  }

  private static func iconData(_ path: String, in archives: [ZipArchive]) -> Data? {
    file(path, in: archives).flatMap { IconImage.isSupported($0.data) ? $0.data : nil }
  }
}

extension BinaryXMLElement {
  fileprivate func flag(_ name: String, id: UInt32) throws -> Bool {
    switch attribute(name, id: id) {
    case .bool(let value): return value
    case .int(let value): return value != 0
    case .string("true"), .string("1"): return true
    case nil, .string("false"), .string("0"): return false
    default: throw PackageError.malformed("Invalid \(name) in AndroidManifest.xml.")
    }
  }

  fileprivate func types(_ name: String, id: UInt32) throws -> Set<String> {
    guard let value = attribute(name, id: id) else { return [] }
    guard case .string(let list) = value else {
      throw PackageError.malformed("Invalid \(name) in AndroidManifest.xml.")
    }
    return Set(
      list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
  }
}
