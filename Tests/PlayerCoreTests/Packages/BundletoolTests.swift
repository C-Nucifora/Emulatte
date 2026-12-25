#if canImport(APKInspector)
  import Foundation
  import Testing

  @testable import APKInspector

  @Suite("Bundletool 1.18.3 APK sets")
  struct BundletoolTests {
    private struct Reference: Decodable {
      struct Spec: Decodable {
        let sdkVersion: Int
        let supportedAbis: [String]
        let supportedLocales: [String]
        let glExtensions: [String]?
        let deviceTier: UInt64?
      }

      struct Fixture: Decodable {
        struct APK: Decodable {
          struct Manifest: Decodable {
            let split: String?
          }
          let path: String
          let manifest: Manifest
        }
        struct Extraction: Decodable {
          let spec: String
          let modules: String?
          let selected: [String]?
        }
        let apks: [APK]
        let extractions: [Extraction]
        let teaDelivery: String?
      }

      let specs: [String: Spec]
      let fixtures: [String: Fixture]
    }

    @Test(arguments: ["control", "install-time", "on-demand", "fast-follow", "texture", "tier"])
    func matchesArm64Extractions(name: String) throws {
      let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/bundletool-1.18.3")
      let reference = try JSONDecoder().decode(
        Reference.self, from: Data(contentsOf: folder.appending(path: "expected.json")))
      let file = name + ".apks"
      let fixture = try #require(reference.fixtures[file])
      let downloadable = fixture.teaDelivery == "FAST_FOLLOW" || fixture.teaDelivery == "ON_DEMAND"
      var checked = 0
      for row in fixture.extractions {
        let spec = try #require(reference.specs[row.spec])
        guard spec.sdkVersion == 35, spec.supportedAbis == ["arm64-v8a"] else { continue }
        let target = BundleTarget(
          glExtensions: spec.glExtensions ?? [], deviceTier: spec.deviceTier ?? 0)
        let archive = try PackageArchive(
          url: folder.appending(path: file), guestSDK: spec.sdkVersion,
          languages: spec.supportedLocales, target: target)
        let summary = archive.summary
        let context = Comment(rawValue: "\(file) \(row.spec) \(row.modules ?? "default")")
        // Explicit module requests can extract downloadable packs. The offline installer
        // skips these packs and blocks installation even when the APK is in the archive.
        let selected = try #require(row.selected)
        let requestedTea = row.modules == "tea" || row.modules == "_ALL_"
        let excluded = downloadable && requestedTea ? ["asset-slices/tea-master.apk"] : []
        let actual = summary.parts.compactMap(\.entryPath)
        #expect((actual + excluded).sorted() == selected.sorted(), context)
        let installed = fixture.apks.filter { selected.contains($0.path) && !excluded.contains($0.path) }
        let skipped = Set(fixture.apks.compactMap(\.manifest.split))
          .subtracting(installed.compactMap(\.manifest.split))
        #expect(summary.skippedSplits.sorted() == skipped.sorted(), context)
        let issues: [CompatibilityIssue] = downloadable ? [.unsupportedAssetPacks(names: ["tea"])] : []
        #expect(summary.compatibility == issues, context)
        checked += 1
      }
      #expect(checked > 0)
    }
  }
#endif
