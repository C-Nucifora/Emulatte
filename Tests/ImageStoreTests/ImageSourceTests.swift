import CryptoKit
import Foundation
import Testing
import TestSupport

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

// One test at a time, so no test spends its own time queued behind its neighbours. The limit is
// for each test. A healthy hosted run took 55 s for a whole suite, so 3 minutes leaves load room
// and still ends a wait that would never return.
@Suite("Android image setup", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct ImageSourceTests {
  private func source(
    _ fixture: Fixture, _ server: any ImageTransport, minimum: Int = 1, index: Int = 1, androidKey: String? = nil,
    appVersion: String = "1.2.0"
  ) throws -> ImageSource {
    let info: [String: Any] = [
      "CFBundleShortVersionString": appVersion,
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
    usual.selection = InstanceSelection(id: UUID())
    usual.save(in: defaults)

    var test = try #require(RuntimeConfiguration.saved(testing: true, in: defaults))
    #expect(test.cpus == 2)
    #expect(test.images == nil && test.selection == nil)
    // An instance picked from the list needs no source path. It still belongs
    // to the ordinary settings, never to a new test configuration.
    usual.images = nil
    usual.selection = InstanceSelection(id: UUID())
    usual.save(in: defaults)
    #expect(RuntimeConfiguration.saved(testing: true, in: defaults)?.selection == nil)
    test.images = URL(filePath: "/test/Images")
    test.selection = InstanceSelection(id: UUID())
    test.save(testing: true, in: defaults)
    #expect(RuntimeConfiguration.saved(in: defaults) == usual)
    #expect(RuntimeConfiguration.saved(testing: true, in: defaults) == test)
  }

  @Test func previewAndImport() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let source = try source(fixture, server)
    let model = ImageSourceModel(source: source)
    await model.check(instance: nil)
    let offer = try #require(model.offer)
    let requests = await server.requests.all.compactMap { $0.url?.lastPathComponent }
    #expect(requests == ["manifest.json", "manifest.json.sig"])
    #expect(!FileManager.default.fileExists(atPath: source.support.path))
    let compressed = server.files.filter { $0.key.hasSuffix(".xz") }.values.reduce(0) { $0 + $1.count }
    #expect(offer.downloadBytes == compressed)
    #expect(offer.fullDownloadBytes == compressed)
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
    settings.storageGB = 32
    var created: InstanceFolder?
    let task = model.installForStart(settings: settings) { images, selection, updated, folder in
      created = folder
      settings.images = images
      settings.selection = selection
      #expect(!updated)
    }
    try await finishInstall(task)
    let selected = try #require(settings.selection)
    #expect(model.message == nil)
    #expect(!model.installing)
    #expect(model.manages(settings.images))
    // The instance is a folder with the app's record. The engine makes the disks.
    let instances = InstanceStore(support: source.support)
    let folder = instances.directory(selected.id)
    try #require(created).check(folder)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Instance.json"])
    let record = try #require(try InstanceRecord.read(in: folder))
    #expect(record.release == InstanceRecord.Release(offer.release))
    #expect(record.release?.identity == offer.release.identity && record.name == "Android")
    let copy = source.images.appending(path: "super.img")
    let original = fixture.root.appending(path: "source-1/super.img")
    #expect(FileManager.default.contentsEqual(atPath: copy.path, andPath: original.path))
    // Its first start installs what the store holds, so there is nothing to offer.
    await model.check(instance: try snapshot(source, selected))
    #expect(model.offer == nil)
    #expect(model.message == nil)
  }

  private let words: Set<String> = [EngineWord.instanceState, EngineWord.updatesInPlace]

  /// An instance as the engine would describe it, without running one.
  private func snapshot(
    _ source: ImageSource, _ selection: InstanceSelection, running release: ImageRelease? = nil,
    clone: Bool = true, engine: Set<String>? = nil
  ) throws -> InstanceSnapshot {
    let store = InstanceStore(support: source.support)
    var record = try store.record(of: selection.id).record
    var state = InstanceState(kind: .none)
    if let release {
      state = InstanceState(
        kind: .confirmed, current: .init(number: 1, label: release.identity, vbmeta: nil),
        android: .init(version: "17", patch: release.android.securityPatch),
        rollback: release.android.rollbackIndex, boot: .green(key: release.android.avbKeySha256),
        dataSize: 1 << 30, canClone: clone)
      record.follow(state)
    }
    return InstanceSnapshot(
      folder: store.directory(selection.id), record: record, state: state, engine: engine ?? words,
      developerEngine: false)
  }

  @Test func cancelThenResumeOnNextLaunch() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let (paused, signal) = AsyncStream.makeStream(of: Void.self)
    server.pause = signal
    let first = try source(fixture, server)
    let model = ImageSourceModel(source: first)
    await model.check(instance: nil)
    var refreshed = false
    let task = model.install(settings: RuntimeConfiguration(), onFailure: {
      #expect(!model.installing && !model.cancelling)
      refreshed = true
    }) { _, _, _ in
      Issue.record("Cancelled setup selected an instance")
    }
    let download = try #require(task)
    defer { download.cancel() }
    try await bounded { @MainActor in
      var iterator = paused.makeAsyncIterator()
      try #require(await iterator.next(isolation: MainActor.shared) != nil)
      model.cancel()
      #expect(model.cancelling)
      await download.value
    }
    #expect(refreshed)
    #expect(!model.cancelling)
    #expect(model.message == ImageSourceModel.explain(ImageStoreError.cancelled))
    #expect(!FileManager.default.fileExists(atPath: first.images.path))
    #expect(!FileManager.default.fileExists(atPath: first.root.appending(path: "Staging").path))

    server.pause = nil
    server.requests = Requests()
    let resumed = ImageSourceModel(source: try source(fixture, server))
    await resumed.check(instance: nil)
    var selected: InstanceSelection?
    let retry = resumed.install(settings: RuntimeConfiguration()) { _, selection, _ in
      selected = selection
    }
    try await finishInstall(retry)
    #expect(selected != nil)
    let chunks = await server.requests.chunks
    #expect(chunks.first?.value(forHTTPHeaderField: "Range") == "bytes=10-")
  }

  @Test func checkAgainResumesTheFirstDownload() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    server.interruptFirstDownload = true
    let first = try source(fixture, server)
    let model = ImageSourceModel(source: first)
    let instances = InstanceStore(support: first.support)
    var settings = RuntimeConfiguration()
    var failures = 0
    await model.check(instance: nil)
    let offer = try #require(model.offer)
    let initial = model.install(settings: settings, onFailure: { failures += 1 }) { _, _, _ in
      Issue.record("The interrupted download selected an instance")
    }
    try await finishInstall(initial)
    #expect(failures == 1 && !model.installing && !model.cancelling)
    #expect(model.offer == nil && model.message == ImageSourceModel.explain(ImageStoreError.download))
    #expect(instances.entries().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: first.images.path))
    #expect(!FileManager.default.fileExists(atPath: first.root.appending(path: "Staging").path))
    let part = first.root.appending(path: "Chunks/" + server.firstChunk + ".part")
    #expect(try Data(contentsOf: part) == server.files[server.firstChunk]?.prefix(10))
    let attempts = await server.requests.chunks.count
    #expect(attempts == 3)

    // Check Again uses the same model and fetches a fresh signed offer.
    await model.check(instance: nil)
    #expect(model.message == nil && model.offer?.release == offer.release)
    var created: InstanceFolder?
    let retry = model.installForStart(settings: settings, onFailure: { failures += 1 }) {
      images, selection, updated, folder in
      #expect(!updated && settings.selection == nil)
      created = folder
      settings.images = images
      settings.selection = selection
    }
    try await finishInstall(retry)
    #expect(failures == 1 && model.message == nil && model.offer == nil && !model.installing)
    let chunks = await server.requests.chunks
    let resumed = try #require(chunks.dropFirst(attempts).first)
    #expect(resumed.url == chunks.first?.url)
    #expect(resumed.value(forHTTPHeaderField: "Range") == "bytes=10-")
    let selection = try #require(settings.selection)
    try #require(created).check(instances.directory(selection.id))
    #expect(instances.entries().map(\.instance) == [selection.id])

    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    settings.save(in: defaults)
    let saved = try #require(RuntimeConfiguration.saved(in: defaults))
    #expect(saved.selection == selection)
    let next = try source(fixture, server)
    let images = try #require(saved.images)
    #expect(try ImageSource.release(of: images, source: next, support: first.support) == offer.release)
    let relaunched = ImageSourceModel(source: next)
    await relaunched.check(instance: try snapshot(next, selection))
    #expect(relaunched.message == nil && relaunched.offer == nil)
    #expect(await server.requests.chunks.count == chunks.count)
    #expect(instances.entries().map(\.instance) == [selection.id])
  }

  @Test func offlineCheckLeavesInstalledImagesAvailable() async throws {
    let fixture = try Fixture()
    let online = try source(fixture, try fixture.make())
    let settings = try await install(online)
    let selected = try #require(settings.selection)
    let offline = try source(fixture, Refusing(code: .notConnectedToInternet))
    let model = ImageSourceModel(source: offline)
    await model.check(instance: try snapshot(offline, selected))
    #expect(model.message == "Emulatte couldn’t check for Android updates. Check your connection and try again.")
    #expect(!model.checking && model.offer == nil)
    let release = try ImageSource.release(of: offline.images, source: offline, support: offline.support)
    #expect(release?.version == "test-1")

    await model.check(instance: nil)
    #expect(model.message == "Emulatte couldn’t check the Android download. Check your connection and try again.")
    #expect(!model.checking && model.offer == nil)
  }

  /// A server that neither answers nor hangs up, behind a transport that ignores
  /// cancellation.
  @MainActor
  private final class Stalled: ImageTransport {
    typealias Release = AsyncStream<Void>.Continuation
    private var entered: AsyncStream<Release>.Continuation?

    func start(_ model: ImageSourceModel) async throws -> (Task<Void, Never>, Release) {
      let (requests, signal) = AsyncStream<Release>.makeStream()
      entered = signal
      defer { entered = nil }
      let check = Task {
        defer { signal.finish() }
        await model.check(instance: nil)
      }
      do {
        let release = try await bounded { @MainActor in
          var iterator = requests.makeAsyncIterator()
          return await iterator.next(isolation: MainActor.shared)
        }
        return (check, try #require(release))
      } catch {
        check.cancel()
        throw error
      }
    }

    private func waitForRelease() async {
      guard let entered else { return }
      let (gate, release) = AsyncStream<Void>.makeStream()
      entered.yield(release)
      // The server ignores cancellation until the test releases its late error.
      do { try await bounded(throughCancellation: true) { for await _ in gate {} } }
      catch { Issue.record(error) }
    }

    nonisolated func get(
      _ request: URLRequest, response: (HTTPURLResponse) throws -> Int, body: (Data) throws -> Void
    ) async throws {
      await waitForRelease()
      #expect(Task.isCancelled)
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
    let server = Stalled()
    let source = try #require(ImageSource(
      info: info, environment: [:], support: fixture.root.appending(path: "Support"),
      transport: server))
    let model = ImageSourceModel(source: source)
    let (check, release) = try await server.start(model)
    #expect(model.checking)
    model.cancel()
    #expect(!model.checking)
    let message = model.message
    #expect(message?.contains("Check again") == true)
    // The late answer changes nothing.
    release.finish()
    try await bounded { @MainActor in await check.value }
    #expect(model.message == message)
    #expect(model.offer == nil && !model.checking)

    // Closing the page says nothing, and doesn't leave the next visit waiting.
    let (closed, answer) = try await server.start(model)
    #expect(model.checking)
    closed.cancel()
    answer.finish()
    try await bounded { @MainActor in await closed.value }
    #expect(!model.checking && model.message == nil)
  }

  @Test func rejectOldOrUnsignedOffersBeforeDownloading() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let model = ImageSourceModel(source: try source(fixture, server, minimum: 2))
    await model.check(instance: nil)
    #expect(model.message == ImageSourceModel.explain(ImageStoreError.belowMinimum(2)))
    #expect(model.offer == nil)
    let low = ImageSourceModel(source: try source(fixture, server, index: 1002))
    await low.check(instance: nil)
    #expect(low.message == ImageSourceModel.explain(ImageStoreError.belowRollbackMinimum(1002)))
    #expect(low.offer == nil)
    let other = ImageSourceModel(source: try source(fixture, server, androidKey: "another key"))
    await other.check(instance: nil)
    #expect(other.message == ImageSourceModel.explain(ImageStoreError.otherAndroidKey))
    #expect(other.offer == nil)
    server.files["manifest.json.sig"] = Data()
    let invalid = ImageSourceModel(source: try source(fixture, server))
    await invalid.check(instance: nil)
    #expect(invalid.message == ImageSourceModel.explain(ImageStoreError.badSignature))
    #expect(invalid.offer == nil)
    #expect(await server.requests.chunks.isEmpty)
  }

  @Test func anUpdateIsOfferedOnlyWhenItKeepsTheData() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let initial = try source(fixture, server)
    let settings = try await install(initial)
    let original = try #require(settings.selection)
    let first = try #require(try initial.installed())

    let changed = try fixture.make(2)
    let next = try source(fixture, changed)
    let notice = ImageSourceModel(source: next)
    let checked = try snapshot(next, original, running: first)
    await notice.check(instance: checked)
    #expect(notice.offer(for: checked)?.isUpdate == true)
    #expect(notice.offer(for: nil) == nil)
    let changedDisks = try snapshot(next, original, running: first, clone: false)
    #expect(notice.offer(for: changedDisks) == nil)
    let update = try #require(notice.offer)
    #expect(update.isUpdate && update.canInstall && update.refusal == nil)
    #expect(update.sequence == 2 && !update.leavesInstance && update.wentBackNote == nil)
    var switched = settings
    switched.selection = InstanceSelection(id: UUID())
    let stale = notice.install(settings: switched) { _, _, _ in
      Issue.record("An offer installed into a different Android instance")
    }
    #expect(stale == nil)
    var invalid = settings
    invalid.storageGB = Int.max
    var refreshed = false
    let failed = notice.install(settings: invalid, onFailure: {
      #expect(!notice.installing && notice.offer == nil)
      refreshed = true
    }) { _, _, _ in Issue.record("Started Android after a failed update") }
    try await finishInstall(failed)
    #expect(refreshed && notice.message != nil)
    // Nothing is downloaded for the decision.
    #expect(await changed.requests.chunks.isEmpty)

    // Each of these ends with an explanation and no download.
    let cases: [(InstanceSnapshot, UpdateDecision.Refusal)] = [
      (try snapshot(next, original, running: first, clone: false), .noClone),
      (try snapshot(next, original, running: first, engine: [EngineWord.instanceState]), .engineTooOld),
    ]
    for (instance, refusal) in cases {
      await notice.check(instance: instance)
      let refused = try #require(notice.offer)
      #expect(!refused.isUpdate && !refused.canInstall)
      #expect(refused.refusal == refusal.explanation)
      let denied = notice.install(settings: settings) { _, _, _ in Issue.record("Changed disks") }
      #expect(denied == nil)
    }
    #expect(await changed.requests.chunks.isEmpty)

    // The same images under a new number are the release that already runs.
    let same = try fixture.renumber(server, to: 3)
    let safe = ImageSourceModel(source: try source(fixture, same))
    await safe.check(instance: try snapshot(next, original, running: first))
    #expect(safe.offer == nil && safe.message == nil)
  }

  /// The engine of the UI smoke test, which keeps instances as the real one does.
  private func simulated(_ fixture: Fixture, _ source: ImageSource, _ selection: InstanceSelection)
    throws -> InstanceTools
  {
    let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let store = InstanceStore(support: source.support)
    let release = try #require(try source.installed())
    // What a first start does before Android runs, with the Android key of the fixtures.
    let start = """
      import sys
      from pathlib import Path
      tests = Path(sys.argv[1])
      sys.path[:0] = [str(tests / "Fixtures"), str(tests / "UISmoke")]
      import image_fixture, instances
      Path(sys.argv[4]).write_bytes(image_fixture.android_key())
      instances.start(Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]), sys.argv[5], 1)[0].close()
      """
    let key = fixture.root.appending(path: "android.avbpubkey")
    try fixture.run([
      "python3", "-B", "-c", start, tests.path, store.directory(selection.id).path,
      source.images.path, key.path, release.identity,
    ])
    let files = RuntimeConfiguration.Files(
      engine: tests.appending(path: "UISmoke/avo-vmm"), boot: .release(try Data(contentsOf: key)),
      canChooseKey: true, renderer: nil, layers: nil, isRelease: false)
    return try InstanceTools(files: files, store: store)
  }

  @Test func anUpdateRunsTheEngineAndGoingBackIsRemembered() async throws {
    let fixture = try Fixture()
    let initial = try source(fixture, try fixture.make())
    let selection = try #require(try await install(initial).selection)
    let tools = try simulated(fixture, initial, selection)
    let first = try #require(try initial.installed())
    let before = try tools.snapshot(of: selection.id, known: initial.knownReleases)
    #expect(before.state.kind == .confirmed && before.state.current?.label == first.identity)
    #expect(before.record.release == InstanceRecord.Release(first))

    let changed = try fixture.make(2)
    let next = try source(fixture, changed)
    let offer = try #require(try await next.check(instance: before).offer)
    #expect(offer.isUpdate)
    let (events, sink) = AsyncStream.makeStream(of: ImageProgress.self)
    let updated = try await next.install(offer, storageGB: 1, tools: tools, progress: sink)
    for await _ in events {}
    #expect(updated.selection == selection && updated.created == nil)
    #expect(await !changed.requests.chunks.isEmpty)
    // The store now holds the new package, and the engine keeps both releases.
    #expect(try next.installed()?.sequence == 2)
    let waiting = try tools.snapshot(of: selection.id)
    #expect(waiting.state.kind == .pending && waiting.state.attempts == 0)
    #expect(waiting.state.current?.label == offer.release.identity)
    #expect(waiting.state.previous?.label == first.identity)
    #expect(waiting.record.waiting == InstanceRecord.Release(offer.release))
    #expect(waiting.record.release == InstanceRecord.Release(first))
    // The waiting release is not offered a second time.
    #expect(try await next.check(instance: waiting).offer == nil)

    let current = try #require(waiting.state.current?.number)
    let back = try tools.revert(selection.id, automatic: true, current: current)
    #expect(back.refusal == nil)
    #expect(back.after.state.kind == .confirmed && back.after.state.current?.label == first.identity)
    #expect(back.after.record.waiting == nil && back.after.record.release == InstanceRecord.Release(first))
    #expect(back.after.record.wentBack?.identity == offer.release.identity)
    #expect(back.after.record.wentBack?.automatic == true)
    let again = try #require(try await next.check(instance: back.after).offer)
    #expect(again.isUpdate && again.wentBackNote?.contains("failed its check") == true)
    // There is nothing left to go back from, and the engine says so.
    let nothing = try tools.revert(selection.id, automatic: false, current: current)
    #expect(nothing.refusal?.word(of: "update") == "not-pending")
  }

  @Test func interruptionAfterSwitchingDisksExplainsHowToFinish() async throws {
    let fixture = try Fixture()
    let initial = try source(fixture, try fixture.make())
    let selection = try #require(try await install(initial).selection)
    let simulator = try simulated(fixture, initial, selection)
    let before = try simulator.snapshot(of: selection.id)
    let next = try source(fixture, try fixture.make(2))
    let offer = try #require(try await next.check(instance: before).offer)

    // Let the simulated engine publish its manifest, then lose its successful exit.
    let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let binary = fixture.root.appending(path: "avo-vmm")
    try FileManager.default.createSymbolicLink(
      at: binary, withDestinationURL: tests.appending(path: "Fixtures/instance-engine.sh"))
    try FileManager.default.createSymbolicLink(
      at: fixture.root.appending(path: "simulator"), withDestinationURL: simulator.engine.binary)
    let response = """
      "$folder/simulator" "$@" || exit $?
      if [ "$1" = update ]; then exit 97; fi
      """
    try Data(response.utf8).write(to: fixture.root.appending(path: "response"))
    let tools = try InstanceTools(binary: binary, boot: simulator.boot, store: simulator.store)
    let (_, progress) = AsyncStream.makeStream(of: ImageProgress.self)
    let error = await #expect(throws: PlayerError.self) {
      try await next.install(offer, storageGB: 1, tools: tools, progress: progress)
    }
    #expect(error?.message == UpdateText.stage(.stopped))
    let waiting = try simulator.snapshot(of: selection.id)
    #expect(waiting.state.kind == .pending && waiting.state.previous == before.state.current)
    #expect(waiting.record.waiting == InstanceRecord.Release(offer.release))
  }

  @Test func aMatchingSignedManifestRecoversOnlyTheWaitingInstance() async throws {
    let fixture = try Fixture()
    let initial = try source(fixture, try fixture.make())
    let selected = try #require(try await install(initial).selection)
    let tools = try simulated(fixture, initial, selected)
    let before = try tools.snapshot(of: selected.id)
    var server = try fixture.make(2)
    let next = try source(fixture, server)
    let offer = try #require(try await next.check(instance: before).offer)
    let (_, progress) = AsyncStream.makeStream(of: ImageProgress.self)
    _ = try await next.install(offer, storageGB: 1, tools: tools, progress: progress)
    try FileManager.default.removeItem(at: next.images)
    try InstanceRecord.update(in: before.folder) { $0.waiting = nil }
    let missing = try tools.snapshot(of: selected.id, known: next.knownReleases)
    #expect(missing.state.kind == .pending && missing.pendingFingerprint == nil)

    server.requests = Requests()
    var invalid = server
    invalid.files["manifest.json.sig"] = Data()
    for rejected in [
      try source(fixture, invalid), try source(fixture, server, minimum: 3),
      try source(fixture, server, index: 1003), try source(fixture, server, androidKey: "other"),
      try source(fixture, try fixture.make(3)),
    ] {
      let model = ImageSourceModel(source: rejected)
      await model.check(instance: missing) { Issue.record("Accepted an unrelated manifest") }
      #expect(model.source.knownReleases(for: selected.id).isEmpty)
      #expect(model.offer?.canInstall != true)
    }

    let model = ImageSourceModel(source: try source(fixture, server))
    var refreshes = 0
    await model.check(instance: missing) { refreshes += 1 }
    #expect(refreshes == 1 && model.offer == nil && model.message == nil)
    #expect(model.source.knownReleases(for: UUID()).isEmpty)
    let notes = model.source.knownReleases(for: selected.id)
    #expect(notes == [InstanceRecord.Release(offer.release)])
    #expect(try InstanceRecord.read(in: before.folder)?.waiting == nil)
    let found = try tools.snapshot(of: selected.id, known: notes)
    #expect(found.pendingFingerprint == offer.release.android.fingerprint)
    #expect(try InstanceRecord.read(in: before.folder)?.waiting == notes.first)
    await model.check(instance: found) { refreshes += 1 }
    #expect(refreshes == 1)
    #expect(await server.requests.chunks.isEmpty)
    let current = try #require(found.state.current?.number)
    _ = try tools.revert(selected.id, automatic: false, current: current)
    let back = try tools.snapshot(of: selected.id, known: notes)
    #expect(back.record.waiting == nil && back.record.release == before.record.release)
  }

  @Test func aDevelopmentBuildReadsAPackageFromAFolder() async throws {
    let fixture = try Fixture()
    _ = try fixture.make()
    let manifest = fixture.root.appending(path: "package-1/manifest.json")
    let info = ["CFBundleShortVersionString": "1.2.0"]
    let environment = [
      "EMULATTE_IMAGE_MANIFEST_URL": manifest.absoluteString,
      "EMULATTE_IMAGE_PUBLIC_KEY": fixture.key.publicKey.pemRepresentation,
    ]
    // A signed copy takes neither the folder nor the key.
    #expect(ImageSource(info: info, environment: environment, signing: Signing(team: "TEAM123456")) == nil)
    let source = try #require(ImageSource(
      info: info, environment: environment, support: fixture.root.appending(path: "Support"),
      signing: Signing()))
    let model = ImageSourceModel(source: source)
    #expect(model.testHost == manifest.deletingLastPathComponent().path)
    #expect(source.root.lastPathComponent == "TestImageStore")
    let settings = try await install(source)
    #expect(model.manages(settings.images))
    try fixture.check(fixture.store(Server(files: [:]), at: source.root), sequence: 1)
  }

  private func finishInstall(_ installation: Task<Void, Never>?) async throws {
    let task = try #require(installation)
    defer { task.cancel() }
    try await bounded { @MainActor in await task.value }
  }

  private func install(_ source: ImageSource) async throws -> RuntimeConfiguration {
    let model = ImageSourceModel(source: source)
    await model.check(instance: nil)
    var settings = RuntimeConfiguration()
    let task = model.install(settings: settings) { images, selection, _ in
      settings.images = images
      settings.selection = selection
    }
    try await finishInstall(task)
    _ = try #require(settings.selection)
    return settings
  }

  @Test func aStoreRecordNobodyCanConfirmIsDownloadedAgainOnlyWhenNeeded() async throws {
    let fixture = try Fixture()
    var server = try fixture.make()
    let source = try source(fixture, server)
    let settings = try await install(source)
    let selection = try #require(settings.selection)
    let release = try #require(try source.installed())
    let firstDownload = await server.requests.chunks.count
    let repair = try fixture.canCloneImages(in: source.images) ? 0 : firstDownload
    try Data("{}".utf8).write(to: source.images.appending(path: "installed.json"))

    server.requests = Requests()
    let model = ImageSourceModel(source: try self.source(fixture, server))
    // An Android that runs this release needs nothing from the store.
    await model.check(instance: try snapshot(source, selection, running: release))
    #expect(model.offer == nil && model.message == nil)
    #expect(await server.requests.chunks.isEmpty)

    // One that has yet to start needs images that the store can vouch for.
    await model.check(instance: try snapshot(source, selection))
    let offer = try #require(model.offer)
    #expect(offer.canInstall && !offer.isUpdate && !offer.leavesInstance)
    var current = settings
    let task = model.installForStart(settings: current) { images, selected, updated, created in
      #expect(created == nil)
      current.images = images
      current.selection = selected
      #expect(!updated)
    }
    try await finishInstall(task)
    // Repair reuses the intact images only when the volume can clone them.
    #expect(await server.requests.chunks.count == repair)
    #expect(try source.installed() == release)
    #expect(current.selection == selection)
    #expect(InstanceStore(support: source.support).entries().count == 1)
    await model.check(instance: try snapshot(source, selection))
    #expect(model.offer == nil && model.message == nil)
  }

  @Test func onlyConfirmedDownloadsNameTheirRelease() async throws {
    let fixture = try Fixture()
    let source = try source(fixture, try fixture.make())
    let support = source.support
    _ = try await install(source)
    let expected = try #require(
      try ImageSource.release(of: source.images, source: source, support: support))
    #expect(expected == (try source.installed()))
    #expect(source.knownReleases == [InstanceRecord.Release(expected)])
    // The engine checks a folder that the user chose.
    #expect(try ImageSource.release(of: fixture.root, source: source, support: support) == nil)
    // The app takes only newer images than when it downloaded these. Any program can
    // put an older signed release and its valid record in the folder.
    for newer in [
      try self.source(fixture, try fixture.make(3), minimum: 2),
      try self.source(fixture, try fixture.make(4), index: 1002),
    ] {
      #expect(newer.knownReleases.isEmpty)
      #expect(throws: PlayerError.self) {
        try ImageSource.release(of: source.images, source: newer, support: support)
      }
    }
    // The app has another Android key than when it downloaded them.
    let rekeyed = try self.source(fixture, try fixture.make(2), androidKey: "another key")
    #expect(rekeyed.knownReleases.isEmpty)
    #expect(throws: PlayerError.self) {
      try ImageSource.release(of: source.images, source: rekeyed, support: support)
    }
    // Without the source that installed them, nothing vouches for these files.
    let unavailable = #expect(throws: PlayerError.self) {
      try ImageSource.release(of: source.images, source: nil, support: support)
    }
    #expect(unavailable?.message.contains(RuntimeLabels.download) == false)
    #expect(unavailable?.message.contains(RuntimeLabels.page) == true)
    try Data("{}".utf8).write(to: source.images.appending(path: "installed.json"))
    let error = #expect(throws: PlayerError.self) {
      try ImageSource.release(of: source.images, source: source, support: support)
    }
    #expect(error?.message.contains("Download Android again") == true)
    #expect(error?.message.contains(RuntimeLabels.page) == true)
    #expect(source.knownReleases.isEmpty)
  }

  @Test func firstBootChecksTheAppVersionAgainAfterDownload() async throws {
    let fixture = try Fixture()
    var server = try fixture.make(2)
    let current = try source(fixture, server)
    let settings = try await install(current)
    let selection = try #require(settings.selection)
    let before = try snapshot(current, selection)
    let release = try #require(try current.installed())

    server.requests = Requests()
    let older = try source(fixture, server, appVersion: "1.1.99")
    #expect(older.knownReleases == [InstanceRecord.Release(release)])
    let error = #expect(throws: ImageStoreError.self) {
      try ImageSource.release(of: older.images, source: older, support: older.support)
    }
    #expect(error == .updateRequired("1.2"))
    #expect(error?.localizedDescription.contains("version 1.2") == true)
    #expect(await server.requests.all.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: before.folder.path) == ["Instance.json"])
    await #expect(throws: ImageStoreError.updateRequired("1.2")) {
      try await older.check(instance: before)
    }

    // The publisher now allows the older app to use the same images.
    let bytes = try #require(server.files["manifest.json"])
    var manifest = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    manifest["minimumAppVersion"] = "1.1"
    let updated = try JSONSerialization.data(withJSONObject: manifest)
    server.files["manifest.json"] = updated
    server.files["manifest.json.sig"] = try fixture.signature(updated)

    // The saved sequence still rules out a downgrade.
    let previous = try source(fixture, fixture.renumber(server, to: 1), appVersion: "1.1.99")
    await #expect(throws: ImageStoreError.downgrade) { try await previous.check(instance: before) }

    let compatible = try source(fixture, server, appVersion: "1.1.99")
    let offer = try #require(try await compatible.check(instance: before).offer)
    #expect(offer.kind == .repair)
    let (_, sink) = AsyncStream.makeStream(of: ImageProgress.self)
    _ = try await compatible.install(offer, storageGB: settings.storageGB, progress: sink)
    #expect(try InstanceRecord.read(in: before.folder) == before.record)
    #expect(try ImageSource.release(of: older.images, source: older, support: older.support) == release)
  }

  @Test func aChangedSystemImageNeedsRepairBeforeFirstBoot() async throws {
    let fixture = try Fixture()
    let source = try source(fixture, try fixture.make())
    let settings = try await install(source)
    let selection = try #require(settings.selection)
    let before = try snapshot(source, selection)
    let image = source.images.appending(path: "super.img")
    var bytes = try Data(contentsOf: image)
    bytes[0] ^= 1
    try bytes.write(to: image)
    #expect(throws: PlayerError.self) {
      try ImageSource.release(of: source.images, source: source, support: source.support)
    }
    let model = ImageSourceModel(source: source)
    await model.check(instance: before)
    #expect(model.offer?.kind == .repair)
    #expect(model.offer?.downloadBytes == model.offer?.fullDownloadBytes)
    let task = model.install(settings: settings) { _, selected, updated in
      #expect(selected == selection && !updated)
    }
    try await finishInstall(task)
    #expect(model.message == nil && model.offer == nil)
    #expect(try InstanceRecord.read(in: before.folder) == before.record)
    let restored = try ImageSource.release(of: source.images, source: source, support: source.support)
    #expect(restored?.identity == before.record.release?.identity)
  }

  @Test func aFirstInstallOfferExpiresWhenTheInstanceStarts() async throws {
    let fixture = try Fixture()
    let original = try source(fixture, try fixture.make())
    let selection = try #require(try await install(original).selection)
    let first = try snapshot(original, selection)
    let next = try source(fixture, try fixture.make(2))
    let offer = try #require(try await next.check(instance: first).offer)
    #expect(offer.kind == .install(leavesInstance: false))
    let tools = try simulated(fixture, original, selection)
    let (_, sink) = AsyncStream.makeStream(of: ImageProgress.self)
    let error = await #expect(throws: PlayerError.self) {
      try await next.install(offer, storageGB: 1, tools: tools, progress: sink)
    }
    #expect(error?.message.contains("Check for updates again") == true)
    #expect(try InstanceRecord.read(in: first.folder) == first.record)
    #expect(try tools.snapshot(of: selection.id).state.kind == .confirmed)
  }

  @Test func aNewReleaseSaysWhenItLeavesAnInstanceBehind() async throws {
    let fixture = try Fixture()
    let first = try fixture.make()
    let model = ImageSourceModel(source: try source(fixture, first))
    await model.check(instance: nil)
    #expect(model.offer?.leavesInstance == false)
    _ = try await install(try source(fixture, first))
    // Setting up again never reuses an instance, whatever its images are.
    await model.check(instance: nil)
    #expect(model.offer?.leavesInstance == true)
    let next = ImageSourceModel(source: try source(fixture, try fixture.make(2)))
    await next.check(instance: nil)
    #expect(next.offer?.leavesInstance == true)
  }

  @Test func problemsOnThisMacStopSetupBeforeTheDownload() async throws {
    let fixture = try Fixture()
    let server = try fixture.make()
    let source = try source(fixture, server)
    let model = ImageSourceModel(source: source)
    await model.check(instance: nil)
    var settings = RuntimeConfiguration()
    settings.storageGB = Int.max
    let invalid = model.install(settings: settings) { _, _, _ in Issue.record("Accepted the disk") }
    try await finishInstall(invalid)
    #expect(model.message?.contains("64, 128, 256 or 512 GB") == true)

    let lock = try SessionLock(support: source.support)
    var refreshed = false
    let locked = model.install(settings: RuntimeConfiguration(), onFailure: {
      #expect(!model.installing)
      refreshed = true
    }) { _, _, _ in
      Issue.record("Ignored the lock")
    }
    try await finishInstall(locked)
    withExtendedLifetime(lock) {}
    #expect(refreshed)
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
      (.publicationUnconfirmed, "Check the disk"), (.destinationChanged, "original folder"),
      (.storage, "Check disk space"),
      (.diskFull, "Free up space"),
      (.freeSpaceUnknown, "restart your Mac"),
      (.cancelled, "resume"),
    ]
    for (error, advice) in cases {
      let text = ImageSourceModel.explain(error)
      #expect(text.contains(advice))
      #expect(!text.contains("image source") && !text.contains("in Runtime"))
      #expect(text.hasSuffix("."))
    }
  }
}
