#if os(macOS)
  import Foundation
  import Synchronization
  import Testing

  @testable import PlayerCore

  @Suite("Bundled engine and renderer")
  struct BundledRuntimeTests {
    @Test func findsTheEngineAndRendererInsideTheBundle() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        #expect(bundled.engine.path == fake.engine.path)
        #expect(bundled.renderer.path == fake.renderer.path)
        #expect(bundled.version == "1.2.3 (45)")
        #expect(bundled.rendererVersion == "emulatte.1")
        #expect(bundled.rendererBuild == "gfxstream-test")
      }
    }

    @Test func oversizedMetadataIsOptionalButTheKeyIsRequired() throws {
      try withFakeApp { fake in
        var data = Data(repeating: 32, count: 1 << 20)
        try data.write(to: fake.key)
        let bundled = try #require(BundledRuntime(app: fake.app))
        let key = try RuntimeChecks.publicKey(fake.key, bundled: bundled)
        #expect(key == data)
        data.append(32)
        try data.write(to: fake.key)
        try data.write(to: fake.renderer.appending(path: "source.properties"))
        try data.write(to: fake.app.appending(path: "Contents/Info.plist"))
        let changed = try #require(BundledRuntime(app: fake.app))
        #expect(changed.version == nil)
        #expect(throws: PlayerError.self) { try changed.floors(isRelease: true) }
        #expect(changed.rendererVersion == nil)
        #expect(throws: PlayerError.self) { try RuntimeChecks.publicKey(fake.key, bundled: changed) }
      }
    }

    @Test func aBundleWithoutBothPartsHasNoDefaults() throws {
      try withFakeApp { fake in
        try files.removeItem(at: fake.renderer)
        #expect(BundledRuntime(app: fake.app) == nil)
      }
      try withFakeApp { fake in
        try files.removeItem(at: fake.engine)
        #expect(BundledRuntime(app: fake.app) == nil)
      }
    }

    @Test func aDeveloperBundleNeedsNoPublicKey() throws {
      try withFakeApp { fake in
        let developer = fake.app.appending(path: "Contents/Helpers/avo-vmm-dev")
        try files.removeItem(at: fake.key)
        try files.moveItem(at: fake.engine, to: developer)
        let checked = try #require(try fake.validate())
        #expect(checked.engine.path == developer.path)
        #expect(checked.boot.state == .orange)
      }
    }

    @Test func aMissingKeyNeverSwitchesToTheDeveloperEngine() throws {
      try withFakeApp { fake in
        try files.removeItem(at: fake.key)
        try makeFile(fake.app.appending(path: "Contents/Helpers/avo-vmm-dev"), mode: 0o755)
        let bundled = try #require(BundledRuntime(app: fake.app))
        #expect(RuntimeConfiguration().engine(with: bundled) == bundled.engine)
        let error = #expect(throws: PlayerError.self) { try fake.validate() }
        #expect(error?.message.contains("public key") == true)
        try makeFile(fake.key, "")
        #expect(throws: PlayerError.self) { try fake.validate() }
      }
    }

    @Test func aDamagedPackageDoesNotOfferDeveloperControls() throws {
      try withFakeApp { fake in
        let release = FakeSignatures(team: "TEAM123456")
        var settings = RuntimeConfiguration()
        settings.images = fake.images
        let missing = #expect(throws: PlayerError.self) {
          try settings.validate(bundled: nil, signing: release)
        }
        #expect(missing?.message == RuntimeLabels.incomplete)

        try Data().write(to: fake.key)
        let emptyKey = #expect(throws: PlayerError.self) { try fake.validate(release) }
        #expect(emptyKey?.message == RuntimeLabels.cannotVerify)

        // No override was saved, so there is no Use Built-in button.
        try files.moveItem(at: fake.engine, to: fake.engine.deletingLastPathComponent().appending(path: "avo-vmm-dev"))
        let missingRelease = #expect(throws: PlayerError.self) { try fake.validate(release) }
        #expect(missingRelease?.message == RuntimeLabels.incomplete)
      }
    }

    @Test func aDeveloperIDBuildKeepsItsImageChecksAndItsKey() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        let signing = FakeSignatures(team: "TEAM123456")
        var settings = RuntimeConfiguration()
        settings.images = fake.images
        // Signed by the same team, so only the engine's kind is wrong.
        settings.executable = fake.root.appending(path: "own/avo-vmm-dev")
        try makeFile(settings.executable!, mode: 0o755)
        var error = #expect(throws: PlayerError.self) {
          try settings.validate(bundled: bundled, signing: signing)
        }
        #expect(error?.message.contains("Use Built-in beside Android support in Android Runtime") == true)
        try settings.validate(bundled: bundled, signing: FakeSignatures())

        settings.executable = nil
        settings.avbKey = fake.root.appending(path: "own.avbpubkey")
        try makeFile(settings.avbKey!, "own")
        error = #expect(throws: PlayerError.self) {
          try settings.validate(bundled: bundled, signing: signing)
        }
        #expect(error?.message.contains("Use Built-in beside Android verification in Android Runtime") == true)
        try settings.validate(bundled: bundled, signing: FakeSignatures())

        // Any program can write a key to the settings, so a missing one is no way in.
        try files.removeItem(at: fake.key)
        error = #expect(throws: PlayerError.self) {
          try settings.validate(bundled: bundled, signing: signing)
        }
        #expect(error?.message.contains("Reinstall") == true)
        try settings.validate(bundled: bundled, signing: FakeSignatures())
      }
    }

    @Test func aStartNamesTheOldestAndroidInTheBundle() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        let signing = FakeSignatures(team: "TEAM123456")
        func minimum(_ settings: RuntimeConfiguration, _ signing: FakeSignatures) throws -> Int? {
          let mode = try settings.bootMode(engine: fake.engine, bundled: bundled, signing: signing)
          guard case .release(_, let minimum) = mode else { return nil }
          return minimum
        }
        var settings = RuntimeConfiguration()
        #expect(try minimum(settings, signing) == 1_796_428_801)
        #expect(try minimum(settings, FakeSignatures()) == 1_796_428_801)
        // Another key has releases of its own.
        settings.avbKey = fake.root.appending(path: "own.avbpubkey")
        try makeFile(settings.avbKey!, "own")
        #expect(try minimum(settings, FakeSignatures()) == nil)

        settings.avbKey = nil
        try fake.writeInfo(floors: false)
        #expect(try minimum(settings, FakeSignatures()) == nil)
        let error = #expect(throws: PlayerError.self) { try minimum(settings, signing) }
        #expect(error?.message.contains("too old") == true)
      }
    }

    /// Everything here is signed by the app's own team.
    @Test func aDeveloperIDBuildOnlyUsesItsOwnEngineAndRenderer() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        let release = FakeSignatures(team: "TEAM123456")
        var settings = RuntimeConfiguration()
        settings.images = fake.images
        try settings.validate(bundled: bundled, signing: release)
        settings.executable = bundled.engine
        try settings.validate(bundled: bundled, signing: release)

        func refuses(_ part: String) throws {
          let error = #expect(throws: PlayerError.self) {
            try settings.validate(bundled: bundled, signing: release)
          }
          #expect(error?.message.contains("Use Built-in beside \(part)") == true)
          try settings.validate(bundled: bundled, signing: FakeSignatures())
        }
        settings.executable = fake.root.appending(path: "old/avo-vmm")
        try makeFile(settings.executable!, mode: 0o755)
        try refuses("Android support")
        settings.executable = nil
        settings.renderer = fake.root.appending(path: "old/Renderer", directoryHint: .isDirectory)
        try makeRenderer(settings.renderer!)
        try refuses("Graphics")
      }
    }

    @Test func aDeveloperIDBuildNeverConnectsToARunningEngine() throws {
      try withFakeApp { fake in
        var settings = RuntimeConfiguration()
        settings.mode = .attach
        settings.activeRuntime = fake.root
        let bundled = BundledRuntime(app: fake.app)
        let refused = #expect(throws: PlayerError.self) {
          try settings.validate(bundled: bundled, signing: FakeSignatures(team: "TEAM123456"))
        }
        #expect(refused?.message.contains("Choose Local engine") == true)
        // A development build gets as far as looking for the sockets.
        let missing = #expect(throws: PlayerError.self) {
          try settings.validate(bundled: bundled, signing: FakeSignatures())
        }
        #expect(missing?.message.contains("control.sock") == true)
      }
    }

    @Test func theEnvironmentCannotSteerADeveloperIDEngine() {
      let set = [
        "HOME": "/Users/me", "PATH": "/usr/bin", "VK_ICD_FILENAMES": "/tmp/evil.json",
        "VK_ADD_LAYER_PATH": "/tmp/evil", "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
        "EMULATTE_SURFACE_PROBE": "/tmp/evil",
      ]
      #expect(
        RuntimeChecks.inheritedEnvironment(set, isRelease: true)
          == ["HOME": "/Users/me", "PATH": "/usr/bin"])
      #expect(RuntimeChecks.inheritedEnvironment(set, isRelease: false) == set)
    }

    @Test func aKeySelectsReleaseAndAnOverrideTakesPrecedence() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        try makeFile(bundled.developerEngine, mode: 0o755)
        let checked = try #require(try fake.validate())
        #expect(checked.engine == bundled.engine)
        #expect(checked.boot.state == BootMode.release(Data("bundled".utf8)).state)
        var settings = RuntimeConfiguration()
        settings.images = fake.images
        let key = fake.root.appending(path: "test.avbpubkey")
        settings.avbKey = key
        #expect(throws: PlayerError.self) {
          try settings.validate(bundled: bundled, signing: FakeSignatures())
        }
        try makeFile(key, "override")
        let restored = try JSONDecoder().decode(
          RuntimeConfiguration.self, from: JSONEncoder().encode(settings))
        let overridden = try #require(
          try restored.checkedFiles(bundled: bundled, signing: FakeSignatures()))
        #expect(overridden.boot.state == BootMode.release(Data("override".utf8)).state)
        settings.executable = bundled.developerEngine
        let explicit = try #require(
          try settings.checkedFiles(bundled: bundled, signing: FakeSignatures()))
        #expect(explicit.boot.state == .orange)
      }
    }

    @Test func anImageIsTheOnlyChoiceABuiltInRuntimeNeeds() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        var settings = RuntimeConfiguration()
        #expect(!settings.isConfigured(with: bundled))
        settings.images = fake.images
        #expect(settings.isConfigured(with: bundled))
        #expect(!settings.isConfigured(with: nil))
        #expect(!settings.isDeveloperEngine)

        let checked = try #require(
          try settings.checkedFiles(bundled: bundled, signing: FakeSignatures()))
        #expect(checked.engine.path == fake.engine.path)
        #expect(checked.renderer?.path == fake.renderer.path)
        #expect(checked.layers?.path == fake.renderer.appending(path: "avo-layer").path)

        // Nothing about the bundle is saved, because the app can move.
        let saved = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        #expect(!saved.contains("Helpers"))
        #expect(!saved.contains("Resources"))
      }
    }

    @Test func withoutABundleNothingIsChosenForYou() throws {
      try withFakeApp { fake in
        var settings = RuntimeConfiguration()
        settings.images = fake.images
        #expect(settings.engine(with: nil) == nil)
        #expect(settings.rendererFolder(with: nil) == nil)
        #expect(throws: PlayerError.self) {
          try settings.validate(bundled: nil, signing: FakeSignatures())
        }
      }
    }

    @Test func aChosenEngineAndRendererReplaceTheBuiltInOnes() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        let developer = fake.root.appending(path: "own/avo-vmm-dev")
        try makeFile(developer, mode: 0o755)
        let renderer = fake.root.appending(path: "own/Renderer", directoryHint: .isDirectory)
        try makeRenderer(renderer)

        var settings = RuntimeConfiguration()
        settings.images = fake.images
        settings.executable = developer
        settings.renderer = renderer
        #expect(settings.isDeveloperEngine)
        let checked = try #require(
          try settings.checkedFiles(bundled: bundled, signing: FakeSignatures()))
        #expect(checked.engine == developer)
        #expect(checked.renderer == renderer)
        // Your own engine writes and loads its own layer.
        #expect(checked.layers == nil)

        settings.executable = nil
        settings.renderer = nil
        #expect(settings.engine(with: bundled) == bundled.engine)
        #expect(settings.rendererFolder(with: bundled) == bundled.renderer)
      }
    }

    @Test func softwareRenderingSurvivesARestartAndCanBeUndone() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        var settings = RuntimeConfiguration()
        settings.images = fake.images
        settings.softwareRendering = true
        let restored = try JSONDecoder().decode(
          RuntimeConfiguration.self, from: JSONEncoder().encode(settings))
        #expect(restored.softwareRendering)
        #expect(restored.rendererFolder(with: bundled) == nil)
        let checked = try #require(
          try restored.checkedFiles(bundled: bundled, signing: FakeSignatures()))
        #expect(checked.renderer == nil)
        #expect(checked.layers == nil)

        settings.softwareRendering = false
        #expect(settings.rendererFolder(with: bundled) == bundled.renderer)
        var fresh = RuntimeConfiguration()
        fresh.images = fake.images
        #expect(settings == fresh)
      }
    }

    @Test func linksIntoFrameworksPassAndAreResolved() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        let libraries = try RuntimeChecks.renderer(bundled.renderer, bundled: bundled)
        #expect(libraries.count == 3)
        for library in libraries {
          #expect(library.deletingLastPathComponent().lastPathComponent == "Frameworks")
        }
      }
    }

    @Test(arguments: [
      "Contents/Resources/Emulatte.avbpubkey",
      "Contents/Resources/Renderer/lib64/libgfxstream_backend.dylib",
      "Contents/Resources/Renderer/lib64/vulkan/libMoltenVK.dylib",
      "Contents/Resources/Renderer/avo-layer/libVkLayer_avo_native_astc.dylib",
      "Contents/Resources/Renderer/avo-layer/VkLayer_avo_native_astc.json",
      "Contents/Resources/Renderer/lib64/vulkan/MoltenVK_icd.json",
    ])
    func aLinkOutOfTheBundleIsRefused(path: String) throws {
      try withFakeApp { fake in
        let outside = fake.root.appending(path: "outside")
        try makeFile(outside)
        let link = fake.app.appending(path: path)
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: outside)
        #expect(throws: PlayerError.self) { try fake.validate() }
      }
    }

    @Test func aBuiltInRendererFolderThatIsItselfALinkOutIsRefused() throws {
      try withFakeApp { fake in
        let outside = fake.root.appending(path: "Renderer", directoryHint: .isDirectory)
        try makeRenderer(outside)
        try files.removeItem(at: fake.renderer)
        try files.createSymbolicLink(at: fake.renderer, withDestinationURL: outside)
        #expect(throws: PlayerError.self) { try fake.validate() }
      }
    }

    @Test func aBuiltInEngineReachedThroughALinkOutIsRefused() throws {
      try withFakeApp { fake in
        let helpers = fake.app.appending(path: "Contents/Helpers")
        let outside = fake.root.appending(path: "Helpers")
        try files.moveItem(at: helpers, to: outside)
        try files.createSymbolicLink(at: helpers, withDestinationURL: outside)
        #expect(throws: PlayerError.self) { try fake.validate() }
      }
    }

    @Test func aMissingLibraryIsNamed() throws {
      try withFakeApp { fake in
        try files.removeItem(at: fake.frameworks.appending(path: "libvulkan.dylib"))
        let error = #expect(throws: PlayerError.self) { try fake.validate() }
        #expect(error?.localizedDescription.contains("lib64/vulkan/libvulkan.dylib") == true)
        #expect(error?.localizedDescription.contains("Reinstall") == true)
      }
    }

    @Test func anEmptyLibraryOrAFolderInItsPlaceIsRefused() throws {
      try withFakeApp { fake in
        let library = fake.frameworks.appending(path: "libvulkan.dylib")
        try Data().write(to: library)
        #expect(throws: PlayerError.self) { try fake.validate() }
        try files.removeItem(at: library)
        try files.createDirectory(at: library, withIntermediateDirectories: false)
        #expect(throws: PlayerError.self) { try fake.validate() }
      }
    }

    @Test func aChosenFolderMayLinkWithinItselfOrIntoTheApp() throws {
      try withFakeApp { fake in
        let bundled = try #require(BundledRuntime(app: fake.app))
        let folder = fake.root.appending(path: "Renderer", directoryHint: .isDirectory)
        try makeRenderer(folder)
        let inside = folder.appending(path: "lib64/libgfxstream_backend.dylib")
        let real = folder.appending(path: "backend.dylib")
        try files.moveItem(at: inside, to: real)
        try files.createSymbolicLink(at: inside, withDestinationURL: real)
        let shared = folder.appending(path: "lib64/vulkan/libvulkan.dylib")
        try files.removeItem(at: shared)
        try files.createSymbolicLink(
          at: shared, withDestinationURL: fake.frameworks.appending(path: "libvulkan.dylib"))
        _ = try RuntimeChecks.renderer(folder, bundled: bundled)

        let outside = fake.root.appending(path: "outside.dylib")
        try makeFile(outside)
        try files.removeItem(at: shared)
        try files.createSymbolicLink(at: shared, withDestinationURL: outside)
        #expect(throws: PlayerError.self) {
          try RuntimeChecks.renderer(folder, bundled: bundled)
        }
      }
    }

    @Test func aChosenFolderCannotLinkToASiblingWithALongerName() throws {
      try withFakeApp { fake in
        let folder = fake.root.appending(path: "Renderer", directoryHint: .isDirectory)
        try makeRenderer(folder)
        let outside = fake.root.appending(path: "Renderer-other/libvulkan.dylib")
        try makeFile(outside)
        let library = folder.appending(path: "lib64/vulkan/libvulkan.dylib")
        try files.removeItem(at: library)
        try files.createSymbolicLink(at: library, withDestinationURL: outside)
        #expect(throws: PlayerError.self) { try RuntimeChecks.renderer(folder, bundled: nil) }
      }
    }

    @Test func aMissingLayerFolderLeavesTheEnvironmentAlone() throws {
      try withFakeApp { fake in
        try files.removeItem(at: fake.renderer.appending(path: "avo-layer"))
        let checked = try #require(try fake.validate())
        #expect(checked.layers == nil)
      }
    }

    @Test func theBundledLayerLeadsTheSearchPath() throws {
      let cache = URL(filePath: "/tmp/cache", directoryHint: .isDirectory)
      let layers = URL(filePath: "/Applications/Emulatte.app/avo-layer")
      let inherited = ["PATH": "/usr/bin", "VK_ADD_LAYER_PATH": "/mine"]
      let environment = try RuntimeChecks.engineEnvironment(
        inherited, cache: cache, layers: layers)
      #expect(environment["VK_ADD_LAYER_PATH"] == "\(layers.path):/mine")
      #expect(environment["AVO_GPU_CACHE_DIR"] == cache.path)
      #expect(environment["PATH"] == "/usr/bin")

      for empty in [[:], ["VK_ADD_LAYER_PATH": ""]] {
        let alone = try RuntimeChecks.engineEnvironment(empty, cache: cache, layers: layers)
        #expect(alone["VK_ADD_LAYER_PATH"] == layers.path)
      }
      let without = try RuntimeChecks.engineEnvironment(inherited, cache: cache, layers: nil)
      #expect(without["VK_ADD_LAYER_PATH"] == "/mine")
      #expect(throws: PlayerError.self) {
        try RuntimeChecks.engineEnvironment(
          [:], cache: cache, layers: URL(filePath: "/Apps: old/avo-layer"))
      }
    }

    @Test func aDeveloperIDBuildChecksEveryMachOItHandsOver() throws {
      try withFakeApp { fake in
        let signing = FakeSignatures(team: "TEAM123456")
        _ = try fake.validate(signing)
        #expect(
          signing.checked.sorted() == [
            "avo-vmm", "libMoltenVK.dylib", "libVkLayer_avo_native_astc.dylib",
            "libgfxstream_backend.dylib", "libvulkan.dylib",
          ])
      }
    }

    @Test(arguments: ["avo-vmm", "libMoltenVK.dylib", "libVkLayer_avo_native_astc.dylib"])
    func aDeveloperIDBuildRefusesAnotherSigner(name: String) throws {
      try withFakeApp { fake in
        let signing = FakeSignatures(team: "TEAM123456", refused: name)
        let error = #expect(throws: PlayerError.self) { try fake.validate(signing) }
        #expect(error?.localizedDescription.hasPrefix(name) == true)
      }
    }

    @Test func anAdHocBuildSkipsTheTeamCheckAndSaysSo() throws {
      try withFakeApp { fake in
        let signing = FakeSignatures(refused: "avo-vmm")
        _ = try fake.validate(signing)
        #expect(signing.checked.isEmpty)
        #expect(signing.teamStatus.contains("skips the team check"))
        #expect(FakeSignatures(team: "TEAM123456").teamStatus.contains("TEAM123456"))
      }
    }

    @Test func anUnreadableSignatureStopsTheStart() throws {
      try withFakeApp { fake in
        #expect(throws: PlayerError.self) { try fake.validate(FakeSignatures(broken: true)) }
      }
    }

    @Test func systemSignaturesRefuseAdHocAndUnsignedFiles() throws {
      try withFakeApp { fake in
        let system = SystemSignatures()
        // The test runner has no Developer ID signature, like a development build.
        #expect(try system.appTeam() == nil)

        let copy = fake.root.appending(path: "copy")
        try files.copyItem(at: URL(filePath: "/usr/bin/true"), to: copy)
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", copy.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        #expect(sign.terminationStatus == 0)

        #expect(!system.isSigned(copy, byTeam: "TEAM123456"))
        #expect(!system.isSigned(fake.engine, byTeam: "TEAM123456"))
        #expect(!system.isSigned(URL(filePath: "/usr/bin/true"), byTeam: "TEAM123456"))
        #expect(!system.isSigned(copy, byTeam: "\" or anchor apple"))
      }
    }
  }

  private final class FakeSignatures: SignatureChecking {
    private let team: String?
    private let refused: String?
    private let broken: Bool
    private let seen = Mutex<[String]>([])

    init(team: String? = nil, refused: String? = nil, broken: Bool = false) {
      self.team = team
      self.refused = refused
      self.broken = broken
    }

    var checked: [String] { seen.withLock { $0 } }

    func appTeam() throws -> String? {
      if broken { throw PlayerError("Unreadable.") }
      return team
    }

    func isSigned(_ file: URL, byTeam team: String) -> Bool {
      seen.withLock { $0.append(file.lastPathComponent) }
      return team == self.team && file.lastPathComponent != refused
    }
  }

  /// The layout that Tools/Release/package.sh writes, with stand-in files.
  private struct FakeApp {
    let root: URL
    var app: URL { root.appending(path: "Emulatte.app", directoryHint: .isDirectory) }
    var engine: URL { app.appending(path: "Contents/Helpers/avo-vmm") }
    var key: URL { app.appending(path: "Contents/Resources/Emulatte.avbpubkey") }
    var frameworks: URL { app.appending(path: "Contents/Frameworks") }
    var renderer: URL {
      app.appending(path: "Contents/Resources/Renderer", directoryHint: .isDirectory)
    }
    var images: URL { root.appending(path: "Images", directoryHint: .isDirectory) }

    func writeInfo(floors: Bool = true) throws {
      var info: [String: Any] = ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45"]
      if floors {
        info[ReleaseFloors.sequenceKey] = 12
        info[ReleaseFloors.rollbackKey] = 1_796_428_801
      }
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appending(path: "Contents/Info.plist"))
    }

    @discardableResult
    func validate(_ signing: FakeSignatures = FakeSignatures()) throws
      -> RuntimeConfiguration.Files?
    {
      let bundled = try #require(BundledRuntime(app: app))
      var settings = RuntimeConfiguration()
      settings.images = images
      return try settings.checkedFiles(bundled: bundled, signing: signing)
    }
  }

  private var files: FileManager { .default }

  private func makeFile(_ url: URL, _ text: String = "stand-in", mode: Int = 0o644) throws {
    try files.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
  }

  private func makeRenderer(_ folder: URL) throws {
    for name in RuntimeChecks.libraries + [RuntimeChecks.loaderManifest] {
      try makeFile(folder.appending(path: name))
    }
  }

  private func withFakeApp(_ body: (FakeApp) throws -> Void) throws {
    let root = files.temporaryDirectory.appending(
      path: "bundled-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: root) }
    let fake = FakeApp(root: root)

    try files.createDirectory(
      at: fake.app.appending(path: "Contents"), withIntermediateDirectories: true)
    try fake.writeInfo()
    try makeFile(fake.engine, mode: 0o755)
    try makeFile(fake.key, "bundled")
    try files.createDirectory(at: fake.images, withIntermediateDirectories: false)

    let view = fake.renderer
    try makeFile(view.appending(path: RuntimeChecks.loaderManifest))
    try makeFile(view.appending(path: RuntimeChecks.layerManifest))
    try makeFile(
      view.appending(path: "source.properties"),
      "Pkg.Desc=test\nPkg.Revision=emulatte.1\nPkg.BuildId=gfxstream-test\n")
    for (link, up) in [
      (RuntimeChecks.libraries[0], "../../../"), (RuntimeChecks.libraries[1], "../../../../"),
      (RuntimeChecks.libraries[2], "../../../../"), (RuntimeChecks.layerLibrary, "../../../"),
    ] {
      let name = URL(filePath: link).lastPathComponent
      try makeFile(fake.frameworks.appending(path: name))
      let url = view.appending(path: link)
      try files.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      // Relative, as codesign seals them.
      try files.createSymbolicLink(
        atPath: url.path, withDestinationPath: "\(up)Frameworks/\(name)")
    }
    try body(fake)
  }
#endif
