import Foundation
import Testing

@testable import APKInspector

@Suite("Android package formats")
struct PackageConformanceTests {
  @Test(arguments: [254, 255, 256])
  func packageNameBytes(_ length: Int) throws {
    let name = "a." + String(repeating: "b", count: length - 2)
    try withFiles([("sample.apk", try makeAPK(name))]) { urls in
      if length <= 255 {
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.packageName == name)
      } else {
        #expect(throws: PackageError.malformed("Invalid package name or manifest root.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }
  }

  @Test(arguments: [-1, 0, 1, 2_147_483_646, 2_147_483_647, 2_147_483_648])
  func versionAndSDKIntegers(_ number: Int) throws {
    let apk = try makeAPK(version: number)
    let sdk = try makeAPK(children: [Node("uses-sdk", [("minSdkVersion", .int(number))])])
    try withFiles([("version.apk", apk), ("sdk.apk", sdk)]) { urls in
      if (0...Int(Int32.max)).contains(number) {
        let version = try PackageArchive(url: urls[0]).summary
        let minimum = try PackageArchive(url: urls[1]).summary
        #expect(version.versionCode == Int64(number))
        #expect(minimum.minSdk == number)
      } else {
        for url in urls {
          #expect(throws: PackageError.malformed("Invalid version or SDK value in AndroidManifest.xml.")) {
            try PackageArchive(url: url)
          }
        }
      }
    }
  }

  @Test func manifestRequiresAStringPackage() throws {
    for root in [
      Node("manifest"), Node("manifest", [("package", .int(1))]),
      Node("manifest", [("package", .string(""))]), Node("application", [("package", .string(playerPackage))]),
    ] {
      let apk = try zip([ZipFile("AndroidManifest.xml", binaryXML(root))])
      try withFiles([("sample.apk", apk)]) { urls in
        #expect(throws: PackageError.malformed("Invalid package name or manifest root.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }
  }

  @Test func looseAndBundledSetsKeepTheSameInstallOrder() throws {
    let base = try makeAPK()
    let split = try makeAPK(split: "config.fr")
    let bundle = try zip([ZipFile("fr.apk", split), ZipFile("base.apk", base)])
    let files = [
      ("fr.apk", split), ("base.apk", base), ("sample.apks", bundle),
      ("sample.apkm", bundle), ("sample.xapk", bundle),
    ]
    try withFiles(files) { urls in
      let results = PackageArchive.inspectBatch(urls)
      let summaries = try results.map { try $0.result.get().summary }
      #expect(summaries.map(\.format) == [.apk, .apks, .apkm, .xapk])
      for summary in summaries {
        #expect(summary.parts.map(\.installName) == ["base.apk", "split_config.fr.apk"])
      }
    }
  }

  @Test(arguments: [
    #"{"split_apks":[{}]}"#, #"{"split_apks":[{"file":42}]}"#,
    #"{"expansions":[{}]}"#, #"{"expansions":[{"file":[]}]}"#,
    #"{"package_name":true}"#, #"{"split_apks":["#, #"{"expansions":[{"file":"#,
  ])
  func xapkMetadata(_ text: String) throws {
    let bundle = try zip([
      ZipFile("base.apk", try makeAPK()), ZipFile("manifest.json", Data(text.utf8)),
    ])
    try withFiles([("sample.xapk", bundle)]) { urls in
      #expect(throws: PackageError.malformed("Invalid XAPK manifest.")) {
        try PackageArchive(url: urls[0])
      }
    }
  }

  @Test(arguments: [254, 255, 256])
  func expansionNameUsesUTF8Bytes(_ length: Int) throws {
    let name = "é" + String(repeating: "a", count: length - 6) + ".obb"
    let bundle = try zip([
      ZipFile("base.apk", try makeAPK()), ZipFile("Android/obb/\(playerPackage)/\(name)", Data()),
    ])
    try withFiles([("sample.xapk", bundle)]) { urls in
      if length <= 255 {
        let summary = try PackageArchive(url: urls[0]).summary
        #expect(summary.obbFiles.first?.name == name)
      } else {
        #expect(throws: PackageError.malformed("A game data file name exceeds 255 UTF-8 bytes.")) {
          try PackageArchive(url: urls[0])
        }
      }
    }
  }

  @Test func tableOfContentsFields() throws {
    // Protobuf retains the last scalar and preserves repeated messages in wire order.
    let message = try ProtoMessage([8, 1, 8, 2, 18, 1, 65, 18, 1, 66, 26, 2, 8, 7])
    #expect(message.varint(1) == 2)
    #expect(try message.strings(2) == ["A", "B"])
    #expect(try message.messages(3).first?.varint(1) == 7)
    for bytes: [UInt8] in [[8], [8, 128], [18], [18, 2], [18, 2, 65]] {
      #expect(throws: PackageError.self, "\(bytes)") { try ProtoMessage(bytes) }
    }
  }

  @Test func resourceTableHeaders() throws {
    let data = resourceTable(label: "Café")
    let table = try ResourceTable(data: data, budget: InspectionBudget())
    #expect(table.values(for: UInt32(labelID)).first?.value == .string("Café"))
    for count in [0, 2, 4, 8, 12, data.count - 1] {
      #expect(throws: PackageError.self, "\(count) bytes") {
        try ResourceTable(data: data.prefix(count), budget: InspectionBudget())
      }
    }
  }

  @Test func iconSignatures() {
    let signatures: [[UInt8]] = [
      [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10], [0xff, 0xd8, 0xff],
      Array("RIFF".utf8) + [4, 0, 0, 0] + Array("WEBP".utf8),
    ]
    for signature in signatures {
      #expect(IconImage.isSupported(Data(signature)))
      #expect(!IconImage.isSupported(Data(signature.dropLast())))
    }
  }
}
