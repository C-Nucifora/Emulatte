import CryptoKit
import Foundation
import Testing

@testable import ImageStore
@testable import PlayerCore

private struct Signing: SignatureChecking {
  var team: String?
  var broken = false

  func appTeam() throws -> String? {
    if broken { throw PlayerError("Unreadable.") }
    return team
  }
  func isSigned(_ file: URL, byTeam team: String) -> Bool { false }
}

@Suite("Android image setup")
@MainActor
struct ImageSourceTests {
  private func source(
    _ fixture: Fixture, _ server: Server, minimum: Int = 1, index: Int = 1, androidKey: String? = nil
  ) throws -> ImageSource {
    let info: [String: Any] = [
      "CFBundleShortVersionString": "1.2.0",
      "EmulatteImageManifestURL": base.appending(path: "manifest.json").absoluteString,
      "EmulatteImagePublicKeys": [
        P256.Signing.PrivateKey().publicKey.pemRepresentation, fixture.key.publicKey.pemRepresentation,
      ],
      ReleaseFloors.sequenceKey: minimum, ReleaseFloors.rollbackKey: index,
    ]
    return try #require(ImageSource(
      info: info, environment: [:], support: fixture.root.appending(path: "Support"),
      transport: server, androidKey: androidKey))
  }

  @Test func noSourceWithoutBothSettings() {
    let info = ["CFBundleShortVersionString": "1.2"]
    let url = base.appending(path: "manifest.json").absoluteString
    #expect(ImageSource(info: info, environment: [:]) == nil)
    #expect(ImageSource(info: info, environment: ["EMULATTE_IMAGE_MANIFEST_URL": url]) == nil)
    let override = [
      "EMULATTE_IMAGE_MANIFEST_URL": url,
      "EMULATTE_IMAGE_PUBLIC_KEY": P256.Signing.PrivateKey().publicKey.pemRepresentation,
    ]
    #expect(ImageSource(info: info, environment: override)?.base == base)
  }

  @Test func aReleaseBuildIgnoresTheEnvironment() throws {
    let own = P256.Signing.PrivateKey().publicKey
    let info: [String: Any] = [
      "CFBundleShortVersionString": "1.2",
      "EmulatteImageManifestURL": "https://publisher.invalid/manifest.json",
      "EmulatteImagePublicKeys": [own.pemRepresentation],
    ]
    let environment = [
      "EMULATTE_IMAGE_MANIFEST_URL": base.appending(path: "manifest.json").absoluteString,
      "EMULATTE_IMAGE_PUBLIC_KEY": P256.Signing.PrivateKey().publicKey.pemRepresentation,
    ]
    for signing in [Signing(team: "TEAM123456"), Signing(broken: true)] {
      let source = try #require(
        ImageSource(info: info, environment: environment, signing: signing))
      #expect(source.base.host() == "publisher.invalid")
      #expect(source.keys.map(\.rawRepresentation) == [own.rawRepresentation])
      #expect(ImageSourceModel(source: source).testHost == nil)
      // Without its Android key or its limits, a signed app takes no images.
      #expect(source.androidKey == "")
      #expect(throws: PlayerError.self) { try source.floors.get() }
      #expect(
        ImageSource(
          info: ["CFBundleShortVersionString": "1.2"], environment: environment, signing: signing)
          == nil)
    }
    let test = try #require(
      ImageSource(info: info, environment: environment, signing: Signing()))
    #expect(ImageSourceModel(source: test).testHost == base.host())
    #expect(test.root.lastPathComponent == "TestImageStore")
    #expect(test.androidKey == nil)
    #expect(try test.floors.get() == nil)
  }

  @Test func aTestSourceLeavesTheUsualSettingsAlone() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(RuntimeConfiguration.saved(testing: true, in: defaults) == nil)
    var usual = RuntimeConfiguration()
    usual.cpus = 2
    usual.images = URL(filePath: "/usual/Images")
    usual.selection = InstanceSelection(id: UUID(), dataSizeGiB: 32, digest: "usual")
    usual.save(in: defaults)

    var test = try #require(RuntimeConfiguration.saved(testing: true, in: defaults))
    #expect(test.cpus == 2)
    #expect(test.images == nil && test.selection == nil)
    test.images = URL(filePath: "/test/Images")
    test.selection = InstanceSelection(id: UUID(), dataSizeGiB: 32, digest: "test")
    test.save(testing: true, in: defaults)
    #expect(RuntimeConfiguration.saved(in: defaults) == usual)
    #expect(RuntimeConfiguration.saved(testing: true, in: defaults) == test)
  }

  @Test func previewAndImport() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let source = try source(fixture, server)
    let model = ImageSourceModel(source: source)
    await model.check(selection: nil)
    let offer = try #require(model.offer)
    #expect(await server.requests.chunks.isEmpty)
    let compressed = server.files.filter { $0.key.hasSuffix(".xz") }.values.reduce(0) { $0 + $1.count }
    #expect(offer.downloadBytes == compressed)
    // Two copies of the same data, with holes in super and userdata.
    #expect(offer.spaceBytes >= compressed + (2 << 20))
    #expect(offer.spaceBytes < compressed + (5 << 20))
    // The store refuses with the same number.
    var full = fixture.store(server)
    full.freeSpace = { _ in 0 }
    let store = full
    let refused = await #expect(throws: ImageStoreError.self) { try await store.install(from: base) }
    #expect(refused == .insufficientSpace(required: offer.spaceBytes, available: 0))
    var settings = RuntimeConfiguration()
    settings.dataSizeGiB = 32
    let task = model.install(settings: settings) { images, selection in
      settings.images = images
      settings.selection = selection
    }
    await task?.value
    let selected = try #require(settings.selection)
    #expect(model.message == nil)
    #expect(!model.installing)
    #expect(model.manages(settings.images))
    #expect(selected.digest == offer.release.identity)
    #expect(selected.dataSizeGiB == 32)
    let snapshot = InstanceStore(support: source.support).directory(for: selected)
    let copy = snapshot.appending(path: "Images/super.img")
    let original = fixture.root.appending(path: "source-1/super.img")
    #expect(FileManager.default.contentsEqual(atPath: copy.path, andPath: original.path))
    await model.check(selection: selected)
    #expect(model.offer == nil)
    #expect(model.message == nil)
  }

  @Test func cancelThenResumeOnNextLaunch() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let (paused, signal) = AsyncStream.makeStream(of: Void.self)
    server.pause = signal
    let first = try source(fixture, server)
    let model = ImageSourceModel(source: first)
    await model.check(selection: nil)
    let task = model.install(settings: RuntimeConfiguration()) { _, _ in
      Issue.record("Cancelled setup selected an instance")
    }
    let download = try #require(task)
    for await _ in paused { break }
    model.cancel()
    #expect(model.cancelling)
    await download.value
    #expect(!model.cancelling)
    #expect(model.message == ImageSourceModel.explain(ImageStoreError.cancelled))
    #expect(!FileManager.default.fileExists(atPath: first.images.path))
    #expect(!FileManager.default.fileExists(atPath: first.root.appending(path: "Staging").path))

    server.pause = nil
    server.requests = Requests()
    let resumed = ImageSourceModel(source: try source(fixture, server))
    await resumed.check(selection: nil)
    var selected: InstanceSelection?
    let retry = resumed.install(settings: RuntimeConfiguration()) { _, selection in selected = selection }
    await retry?.value
    #expect(selected != nil)
    let chunks = await server.requests.chunks
    #expect(chunks.first?.value(forHTTPHeaderField: "Range") == "bytes=10-")
  }

  /// A server that neither answers nor hangs up, behind a transport that ignores
  /// cancellation.
  private struct Stalled: ImageTransport {
    func get(
      _ request: URLRequest, response: (HTTPURLResponse) throws -> Int, body: (Data) throws -> Void
    ) async throws {
      await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
      throw URLError(.timedOut)
    }
  }

  @Test func cancelEndsTheCheckWithoutWaitingForTheServer() async throws {
    let fixture = try Fixture()
    let info: [String: Any] = [
      "CFBundleShortVersionString": "1.2.0",
      "EmulatteImageManifestURL": base.appending(path: "manifest.json").absoluteString,
      "EmulatteImagePublicKeys": [fixture.key.publicKey.pemRepresentation],
    ]
    let source = try #require(ImageSource(
      info: info, environment: [:], support: fixture.root.appending(path: "Support"),
      transport: Stalled()))
    let model = ImageSourceModel(source: source)
    let check = Task { await model.check(selection: nil) }
    while !model.checking { await Task.yield() }
    model.cancel()
    #expect(!model.checking)
    let message = try #require(model.message)
    #expect(message.contains("Check again"))
    // The late answer changes nothing.
    await check.value
    #expect(model.message == message)
    #expect(model.offer == nil && !model.checking)

    // Closing the page says nothing, and doesn't leave the next visit waiting.
    let closed = Task { await model.check(selection: nil) }
    while !model.checking { await Task.yield() }
    closed.cancel()
    await closed.value
    #expect(!model.checking && model.message == nil)
  }

  @Test func rejectOldOrUnsignedOffersBeforeDownloading() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let model = ImageSourceModel(source: try source(fixture, server, minimum: 2))
    await model.check(selection: nil)
    #expect(model.message == ImageSourceModel.explain(ImageStoreError.belowMinimum(2)))
    #expect(model.offer == nil)
    let low = ImageSourceModel(source: try source(fixture, server, index: 1002))
    await low.check(selection: nil)
    #expect(low.message == ImageSourceModel.explain(ImageStoreError.belowRollbackMinimum(1002)))
    #expect(low.offer == nil)
    let other = ImageSourceModel(source: try source(fixture, server, androidKey: "another key"))
    await other.check(selection: nil)
    #expect(other.message == ImageSourceModel.explain(ImageStoreError.otherAndroidKey))
    #expect(other.offer == nil)
    server.files["manifest.json.sig"] = Data()
    let invalid = ImageSourceModel(source: try source(fixture, server))
    await invalid.check(selection: nil)
    #expect(invalid.message == ImageSourceModel.explain(ImageStoreError.badSignature))
    #expect(invalid.offer == nil)
    #expect(await server.requests.chunks.isEmpty)
  }

  @Test func updateKeepsTheSelectedDisk() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let initial = try source(fixture, server)
    let model = ImageSourceModel(source: initial)
    await model.check(selection: nil)
    var settings = RuntimeConfiguration()
    let task = model.install(settings: settings) { images, selection in
      settings.images = images
      settings.selection = selection
    }
    await task?.value
    let original = try #require(settings.selection)
    let disk = InstanceStore(support: initial.support).directory(for: original)
      .appending(path: "userdata.img")
    let marker = Data("saved data".utf8)
    try marker.write(to: disk)

    let changed = try fixture.make(2)
    let notice = ImageSourceModel(source: try source(fixture, changed))
    await notice.check(selection: original)
    let update = try #require(notice.offer)
    #expect(update.isUpdate && !update.canInstall)
    #expect(update.sequence == 2)
    let denied = notice.install(settings: settings) { _, _ in Issue.record("Changed disks") }
    #expect(denied == nil)
    #expect(await changed.requests.chunks.isEmpty)

    let same = try fixture.renumber(server, to: 3)
    let safe = ImageSourceModel(source: try source(fixture, same))
    await safe.check(selection: original)
    #expect(safe.offer?.canInstall == true)
    var selected: InstanceSelection?
    let install = safe.install(settings: settings) { _, selection in selected = selection }
    await install?.value
    #expect(selected == original)
    #expect(await same.requests.chunks.isEmpty)
    #expect(try Data(contentsOf: disk) == marker)
    await model.check(selection: original)
    #expect(model.message == ImageSourceModel.explain(ImageStoreError.downgrade))
    #expect(model.offer == nil)
  }

  private func install(_ source: ImageSource) async throws -> RuntimeConfiguration {
    let model = ImageSourceModel(source: source)
    await model.check(selection: nil)
    var settings = RuntimeConfiguration()
    let task = model.install(settings: settings) { images, selection in
      settings.images = images
      settings.selection = selection
    }
    await task?.value
    _ = try #require(settings.selection)
    return settings
  }

  @Test(arguments: [false, true]) func aRecordNobodyCanConfirmGetsRepaired(firstRun: Bool)
    async throws
  {
    let fixture = try Fixture()
    var server = try fixture.make()
    let source = try source(fixture, server)
    let settings = try await install(source)
    try Data("{}".utf8).write(to: source.images.appending(path: "installed.json"))

    server.requests = Requests()
    let model = ImageSourceModel(source: try self.source(fixture, server))
    var current = firstRun ? RuntimeConfiguration() : settings
    await model.check(selection: current.selection)
    let offer = try #require(model.offer)
    #expect(model.message == nil)
    #expect(offer.canInstall)
    #expect(offer.isRepair == !firstRun)
    let task = model.install(settings: current) { images, selection in
      current.images = images
      current.selection = selection
    }
    await task?.value
    // The images themselves were fine, and so was the disk made from them.
    #expect(await server.requests.chunks.isEmpty)
    #expect(current.selection == settings.selection)
    await model.check(selection: current.selection)
    #expect(model.offer == nil && model.message == nil)
  }

  @Test func onlyConfirmedDownloadsBecomeANewInstance() async throws {
    let fixture = try Fixture()
    let source = try source(fixture, try fixture.make())
    let support = source.support
    let settings = try await install(source)
    let expected = try #require(
      try ImageSource.identity(of: source.images, source: source, support: support))
    #expect(expected == settings.selection?.digest)
    // The engine checks a folder that the user chose.
    #expect(try ImageSource.identity(of: fixture.root, source: source, support: support) == nil)
    // The app takes only newer images than when it downloaded these. Any program can
    // put an older signed release and its valid record in the folder.
    for newer in [
      try self.source(fixture, try fixture.make(3), minimum: 2),
      try self.source(fixture, try fixture.make(4), index: 1002),
    ] {
      #expect(throws: PlayerError.self) {
        try ImageSource.identity(of: source.images, source: newer, support: support)
      }
    }
    // The app has another Android key than when it downloaded them.
    let rekeyed = try self.source(fixture, try fixture.make(2), androidKey: "another key")
    #expect(throws: PlayerError.self) {
      try ImageSource.identity(of: source.images, source: rekeyed, support: support)
    }
    // Without the source that installed them, nothing vouches for these files.
    #expect(throws: PlayerError.self) {
      try ImageSource.identity(of: source.images, source: nil, support: support)
    }

    try Data("changed".utf8).write(to: source.images.appending(path: "boot.img"))
    let instances = InstanceStore(support: support)
    func count() throws -> Int {
      try FileManager.default.contentsOfDirectory(
        atPath: support.appending(path: "Instances").path).count
    }
    let before = try count()
    let error = #expect(throws: PlayerError.self) {
      try instances.resolve(
        source: source.images, names: Manifest.names, selection: nil, dataSizeGiB: 32,
        expecting: expected)
    }
    #expect(error?.message.contains("Download Android again") == true)
    #expect(try count() == before)

    try Data("{}".utf8).write(to: source.images.appending(path: "installed.json"))
    #expect(throws: PlayerError.self) {
      try ImageSource.identity(of: source.images, source: source, support: support)
    }
  }

  @Test func aNewReleaseSaysWhenItLeavesAnInstanceBehind() async throws {
    let fixture = try Fixture()
    let first = try fixture.make()
    let model = ImageSourceModel(source: try source(fixture, first))
    await model.check(selection: nil)
    #expect(model.offer?.leavesInstance == false)
    _ = try await install(try source(fixture, first))
    await model.check(selection: nil)
    #expect(model.offer?.leavesInstance == false)
    let next = ImageSourceModel(source: try source(fixture, try fixture.make(2)))
    await next.check(selection: nil)
    #expect(next.offer?.leavesInstance == true)
  }

  @Test func problemsOnThisMacStopSetupBeforeTheDownload() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let source = try source(fixture, server)
    let model = ImageSourceModel(source: source)
    await model.check(selection: nil)
    var settings = RuntimeConfiguration()
    settings.dataSizeGiB = Int.max
    await model.install(settings: settings) { _, _ in Issue.record("Accepted the disk") }?.value
    #expect(model.message?.contains("whole number of GiB") == true)

    let lock = try SessionLock(support: source.support)
    await model.install(settings: RuntimeConfiguration()) { _, _ in
      Issue.record("Ignored the lock")
    }?.value
    withExtendedLifetime(lock) {}
    #expect(model.message == "Another copy of Emulatte is managing this session.")
    #expect(await server.requests.chunks.isEmpty)
    #expect(model.offer?.canInstall == true)
  }

  @Test func storeErrorsGiveNextSteps() {
    let cases: [(ImageStoreError, String)] = [
      (.insecureURL, "HTTPS"), (.download, "Check your connection"),
      (.tooLarge, "Check for a newer release"), (.badSignature, "Update Emulatte"),
      (.badManifest, "Check for a newer release"), (.updateRequired("2.1"), "version 2.1"),
      (.downgrade, "Check for a newer release"), (.otherAndroidKey, "Update Emulatte"),
      (.belowMinimum(7), "Check for a newer release"),
      (.belowRollbackMinimum(7), "Check for a newer release"), (.releaseChanged, "Check the new download size"),
      (.sequenceConflict(41), "Release 41"), (.damagedChunk, "Try the download again"),
      (.invalidXZ, "Check for a newer release"), (.decoderMemory, "Check for a newer release"),
      (.imageMismatch("boot.img"), "boot.img"), (.insufficientSpace(required: 50, available: 25),
        "50 bytes and 25 are free"),
      (.busy, "Wait for it to finish"), (.untrustedRecord, "Download it again"),
      (.publicationUnconfirmed, "Check the disk"), (.storage, "Check disk space"),
      (.cancelled, "resume"),
    ]
    for (error, advice) in cases {
      let text = ImageSourceModel.explain(error)
      #expect(text.contains(advice))
      #expect(text.hasSuffix("."))
    }
  }
}
