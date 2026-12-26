#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  struct HostileCampaignTests {
    enum Container: CaseIterable {
      case apk, deflated, apks, xapk, zip64, signed
    }

    @Test(arguments: Container.allCases)
    func readsValidPackages(container: Container) throws {
      let package = try Sample.container(container)
      try Inspection.run { inspection in
        #expect(inspection.open(package, String(describing: container)))
      }
    }
  }

  /// Small valid packages that reach every parser.
  private enum Sample {
    private static let base = Result { try makeAPK() }
    private static let french = Result { try makeAPK(split: "config.fr") }
    private static let levels = Result { try makeAPK(split: "levels") }

    static var manifest: Data {
      binaryXML(
        Node(
          "manifest",
          [
            ("package", .string(playerPackage)), ("versionCode", .int(7)),
            ("versionName", .string("1.0")),
          ],
          [
            Node("uses-sdk", [("minSdkVersion", .int(24)), ("targetSdkVersion", .int(35))]),
            Node("uses-permission", [("name", .string("android.permission.INTERNET"))]),
            Node("application", [("label", .reference(labelID)), ("icon", .reference(labelID))]),
          ]))
    }

    /// The one string is both the label and the path of the icon.
    static var resources: Data { resourceTable(label: "res/icon.xml") }

    static var icon: Data {
      binaryXML(
        Node("adaptive-icon", [], [Node("background", [("drawable", .reference(labelID))])]))
    }

    /// toc.pb with one variant of two splits and one install-time asset pack.
    static var contents: Data {
      typealias H = Hostile
      func apk(_ path: String, _ id: String, master: Bool, targeting: Data = Data()) -> Data {
        H.field(
          2, H.field(1, targeting), H.field(2, Data(path.utf8)),
          H.field(3, H.field(1, Data(id.utf8)), H.field(2, value: master ? 1 : 0)),
          H.field(7, H.field(1, Data(id.utf8)), H.field(2, value: master ? 1 : 0)))
      }
      let french = H.field(3, H.field(1, Data("fr".utf8)))
      let minimum = H.field(1, H.field(1, H.field(1, H.field(1, H.field(1, value: 21)))))
      let variant = H.field(
        1, minimum,
        H.field(
          2,
          apk("splits/base-master.apk", "", master: true),
          apk("splits/base-fr.apk", "config.fr", master: false, targeting: french)))
      let pack = H.field(
        3, H.field(1, H.field(1, Data("levels".utf8)), H.field(4, value: 1)),
        apk("asset-slices/levels-master.apk", "levels", master: true))
      return variant + pack
    }

    static var listing: Data {
      let obb = "Android/obb/\(playerPackage)/main.7.\(playerPackage).obb"
      return Data(
        """
        {"package_name":"\(playerPackage)","name":"Player","version_code":7,
         "split_apks":[{"file":"base.apk","id":"base"},{"file":"fr.apk","id":"config.fr"}],
         "expansions":[{"file":"data.obb","install_path":"\(obb)"}]}
        """.utf8)
    }

    static func apk(deflated: Bool = false) throws -> Data {
      try zip([
        ZipFile("AndroidManifest.xml", manifest, deflated: deflated),
        ZipFile("resources.arsc", resources),
        ZipFile("res/icon.xml", icon),
        ZipFile("lib/arm64-v8a/libplayer.so", Data("code".utf8)),
      ])
    }

    static func apks() throws -> Data {
      try zip([
        ZipFile("splits/base-master.apk", try base.get()),
        ZipFile("splits/base-fr.apk", try french.get(), deflated: true),
        ZipFile("asset-slices/levels-master.apk", try levels.get()),
        ZipFile("toc.pb", contents),
      ])
    }

    static func xapk() throws -> Data {
      try zip([
        ZipFile("manifest.json", listing),
        ZipFile("base.apk", try base.get()),
        ZipFile("fr.apk", try french.get(), deflated: true),
        ZipFile("data.obb", Data("game data".utf8), deflated: true),
      ])
    }

    static func container(_ container: HostileCampaignTests.Container) throws
      -> (name: String, data: Data)
    {
      switch container {
      case .apk: ("player.apk", try apk())
      case .deflated: ("player.apk", try apk(deflated: true))
      case .apks: ("player.apks", try apks())
      case .xapk: ("player.xapk", try xapk())
      case .zip64: ("player.apk", zip64())
      case .signed: ("player.apk", try signed())
      }
    }

    /// Every field that ZIP64 can widen is widened.
    private static func zip64() -> Data {
      let name = Array("AndroidManifest.xml".utf8)
      let content = manifest
      var zip = Hostile.Zip()
      var extra = Data()
      extra.append16(1)
      extra.append16(24)
      for value in [content.count, content.count, 0] {
        extra.append(Hostile.little(UInt64(value), 8))
      }
      zip.add(name, content, extra: extra)
      var record = zip.records[0]
      for offset in [20, 24, 42] {
        record.replaceSubrange(offset..<offset + 4, with: Hostile.little(0xFFFF_FFFF, 4))
      }
      let body = zip.body
      let end64 = Hostile.Zip.end64(
        count: 1, size: record.count, offset: body.count, at: body.count + record.count)
      return body + record + end64
        + Hostile.Zip.end(count: 0xFFFF, size: 0xFFFF_FFFF, offset: 0xFFFF_FFFF)
    }

    /// The inspector skips the signing block between the entries and the directory.
    private static func signed() throws -> Data {
      let zip = Hostile.Zip([("AndroidManifest.xml", manifest)])
      var pair = Data()
      for value in [20, 0x7109_871a, 12, 4, 0] { pair.append32(value) }
      var size = Data()
      size.append(Hostile.little(UInt64(pair.count + 24), 8))
      let block = size + pair + size + Data("APK Sig Block 42".utf8)
      let body = zip.body + block
      return body + zip.directory
        + Hostile.Zip.end(count: 1, size: zip.directory.count, offset: body.count)
    }
  }
#endif
