import EngineClient
import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite("Engine and image capabilities")
struct RuntimeGatesTests {
  private func withInstance(_ body: (UUID, InstanceStore) throws -> Void) throws {
    let store = InstanceStore(
      support: FileManager.default.temporaryDirectory.appending(path: "gates-\(UUID().uuidString)"))
    defer { try? FileManager.default.removeItem(at: store.support) }
    try body(try store.create(release: nil).id, store)
  }

  private let engine: Set<String> = ["camera-facing", "return-free-memory"]
  private let image: Set<String> = ["external-camera", "keyboard", "virtio-balloon"]

  @Test func onlyReuseFeaturesForTheSameImage() {
    var state = InstanceFeatures()
    state.image = image
    #expect(state.cachedImage(for: "new", pending: true).isEmpty)
    state.imageIdentity = "old"
    #expect(state.cachedImage(for: "new", pending: false).isEmpty)
    #expect(state.cachedImage(for: "old", pending: false) == image)
    let unknown = RuntimeGates(engine: [], image: [], engineKnown: false)
    #expect(unknown.localNetworkMessage(allowed: false).contains("couldn’t check"))
  }

  @Test func bootUsesOnlyThisImagesFeatures() throws {
    try withInstance { id, store in
      var saved = InstanceFeatures()
      saved.image = image
      saved.returnFreeMemory = true
      saved.imageIdentity = "previous"
      try saved.save(id, store: store)
      func arguments(_ identity: String) -> [String] {
        RuntimeGates.bootOptions(
          for: id, engine: engine, cameraAuthorized: true, imageIdentity: identity,
          pending: true, store: store).arguments
      }
      #expect(arguments("previous").contains("--return-free-memory"))
      #expect(arguments("new").isEmpty)
    }
  }

  @Test func instanceKeepsItsOwnImageReportAndPreference() throws {
    try withInstance { instance, store in try keepsItsOwn(instance, store) }
  }

  private func keepsItsOwn(_ instance: UUID, _ store: InstanceStore) throws {
    var state = InstanceFeatures.load(instance, store: store)
    #expect(state.image.isEmpty)
    #expect(!state.returnFreeMemory)
    state.image = image
    try state.save(instance, store: store)
    #expect(InstanceFeatures.load(instance, store: store) == state)
    #expect(RuntimeGates.bootOptions(
      for: instance, engine: engine, cameraAuthorized: true, store: store
    ).arguments.isEmpty)

    state.returnFreeMemory = true
    try state.save(instance, store: store)
    #expect(InstanceFeatures.load(instance, store: store) == state)
    #expect(InstanceFeatures.load(UUID(), store: store) == InstanceFeatures())
    // The settings are in the instance's own record, beside the engine's files.
    let record = try #require(try InstanceRecord.read(in: store.directory(instance)))
    #expect(record.setting("features", as: InstanceFeatures.self) == state)
    // Another instance has its own.
    let other = try store.create(release: nil).id
    #expect(InstanceFeatures.load(other, store: store) == InstanceFeatures())
    state.image = []
    try state.save(instance, store: store)
    #expect(InstanceFeatures.load(instance, store: store) == state)
    #expect(RuntimeGates.bootOptions(
      for: instance, engine: engine, cameraAuthorized: true, store: store
    ).arguments.isEmpty)
  }

  @Test func olderInstancesKeepTheirSettingsAndStartWithLocalAccessOff() throws {
    try withInstance { instance, store in
      let old = #"{"image":["virtio-balloon"],"returnFreeMemory":true}"#
      let features = try JSONDecoder().decode(JSONValue.self, from: Data(old.utf8))
      try store.save(features, as: "features", of: instance)
      let saved = InstanceFeatures.load(instance, store: store)
      #expect(saved.image == ["virtio-balloon"])
      #expect(saved.returnFreeMemory)
      #expect(!saved.returnFreeSpace)
      #expect(!saved.allowLocalNetwork)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func returningSpaceNeedsBothTheEngineAndTheSavedChoice(supported: Bool, enabled: Bool) throws {
    try withInstance { instance, store in
      var state = InstanceFeatures.load(instance, store: store)
      #expect(!state.returnFreeSpace)
      state.returnFreeSpace = enabled
      try state.save(instance, store: store)
      let words: Set<String> = supported ? ["return-free-space"] : ["return-free-memory"]
      let options = RuntimeGates.bootOptions(
        for: instance, engine: words, cameraAuthorized: false, store: store)
      #expect(options.arguments == (supported && enabled ? ["--return-free-space"] : []))
      let other = try store.create(release: nil).id
      #expect(!InstanceFeatures.load(other, store: store).returnFreeSpace)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func reportsAnUnsupportedDiskOnlyWhenReturningSpace(supported: Bool, enabled: Bool) {
    let gates = RuntimeGates(engine: supported ? ["return-free-space"] : [], image: [])
    #expect(gates.spaceReturnMessage(enabled: enabled, unsupported: nil) == nil)
    #expect(gates.spaceReturnMessage(enabled: enabled, unsupported: 0) == nil)
    let message = gates.spaceReturnMessage(enabled: enabled, unsupported: 1)
    #expect((message != nil) == (supported && enabled))
  }

  @Test func localAccessNeedsEngineSupportAndConsentForThisInstance() throws {
    try withInstance { instance, store in
      let other = try store.create(release: nil).id
      var state = InstanceFeatures.load(instance, store: store)
      #expect(!state.allowLocalNetwork)
      for allowed in [false, true, false] {
        state.allowLocalNetwork = allowed
        try state.save(instance, store: store)
        #expect(InstanceFeatures.load(instance, store: store) == state)
        #expect(!InstanceFeatures.load(other, store: store).allowLocalNetwork)
        for supported in [false, true] {
          let words: Set<String> = supported ? ["local-network-guard"] : ["loopback-guard"]
          let options = RuntimeGates.bootOptions(
            for: instance, engine: words, cameraAuthorized: false, store: store)
          #expect(options.arguments == (supported && allowed ? ["--allow-local-network"] : []))
        }
      }
    }
  }

  @Test func aFailedNetworkRevocationReportsThatTheOldGrantStillApplies() throws {
    try withInstance { instance, store in
      var state = InstanceFeatures()
      state.allowLocalNetwork = true
      try state.save(instance, store: store)
      let folder = store.directory(instance)
      let files = FileManager.default
      try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
      defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
      guard !files.isWritableFile(atPath: folder.path) else { return }
      state.allowLocalNetwork = false
      #expect(throws: PlayerError.self) { try state.save(instance, store: store) }
      let options = RuntimeGates.bootOptions(
        for: instance, engine: ["local-network-guard"], cameraAuthorized: false, store: store)
      #expect(options.arguments == ["--allow-local-network"])
    }
  }

  @Test func localNetworkMessageDescribesWhatTheEngineCanEnforce() {
    let supported = RuntimeGates(engine: ["local-network-guard"], image: [])
    #expect(supported.localNetworkMessage(allowed: false) ==
      "Off by default. Turn this on for local multiplayer, smart-home apps or servers on your network. Android apps can then reach nearby devices and network services on this Mac. macOS may also ask for permission. Changes take effect the next time Android starts.")
    #expect(supported.localNetworkMessage(allowed: true) ==
      "Changes take effect the next time Android starts. With access on, Android apps can reach nearby devices and network services on this Mac. macOS may also ask for permission. If you can’t connect, check Emulatte in System Settings > Privacy & Security > Local Network.")

    let unsupported = RuntimeGates(engine: ["loopback-guard"], image: ["local-network-guard"])
    for allowed in [false, true] {
      #expect(unsupported.localNetworkMessage(allowed: allowed) ==
        "This engine does not restrict local network access. Android apps may reach nearby devices and network services on this Mac.")
    }
  }

  @Test func cameraAndMemoryNeedBothWordsAndConsent() throws {
    try withInstance { instance, store in try needsBoth(instance, store) }
  }

  private func needsBoth(_ instance: UUID, _ store: InstanceStore) throws {
    try CameraSettings(enabled: true, facing: .back).save(instance, store: store)
    var state = InstanceFeatures()
    state.returnFreeMemory = true
    typealias Support = (words: Set<String>, camera: Bool, memory: Bool)
    let engines: [Support] = [
      ([], false, false), (["camera-facing"], true, false),
      (["return-free-memory"], false, true), (engine, true, true),
    ]
    let images: [Support] = [
      ([], false, false), (["external-camera"], true, false),
      (["virtio-balloon"], false, true), (image, true, true),
    ]
    for binary in engines {
      for guest in images {
        state.image = guest.words
        try state.save(instance, store: store)
        let gates = RuntimeGates(engine: binary.words, image: guest.words)
        let camera = binary.camera && guest.camera
        let memory = binary.memory && guest.memory
        #expect(gates.camera == camera)
        #expect(gates.memoryReturn == memory)
        for authorized in [false, true] {
          let options = RuntimeGates.bootOptions(
            for: instance, engine: binary.words, cameraAuthorized: authorized, store: store)
          let expected: EngineCamera? = camera && authorized ? .back : nil
          #expect(options.camera == expected)
          var arguments = expected == nil ? [] : ["--cameras", "back"]
          if memory { arguments.append("--return-free-memory") }
          #expect(options.arguments == arguments)
        }
      }
    }
  }

  @Test(.timeLimit(.minutes(2))) func cancelStopsAnEngineThatIsSlowToAnswer() async throws {
    try await withTemporaryFolder { folder in
      let script = """
        : > "$0.started"
        exec sleep 50
        """
      let binary = try InstanceEngineTests.binary(in: folder, script: script)
      let query = Task.detached { try EngineBinary.features(from: binary) }
      // The probe waits on one of the few threads that run test code. A cancel
      // that needed one of those threads too could wait behind the probe until
      // its deadline, so the cancel comes from a thread of its own.
      Thread.detachNewThread {
        let files = FileManager.default
        while !files.fileExists(atPath: binary.path + ".started") {
          // The folder goes when the test ends.
          guard files.fileExists(atPath: folder.path) else { return }
          Thread.sleep(forTimeInterval: 0.01)
        }
        query.cancel()
      }
      // Without the cancel this would wait for the probe deadline.
      await #expect(throws: CancellationError.self) { try await query.value }
    }
  }

  /// The engine neither prints a reply nor exits before the deadline.
  @Test(.timeLimit(.minutes(2))) func anEngineThatIsTooSlowIsAnErrorAndNotAnOldEngine() async throws {
    try await withTemporaryFolder { folder in
      let binary = try InstanceEngineTests.binary(in: folder, script: "exec sleep 50")
      #expect(throws: PlayerError.self) {
        try EngineBinary.features(from: binary, timeout: .milliseconds(200))
      }
      #expect(throws: PlayerError.self) {
        try EngineBinary.identity(from: binary, timeout: .milliseconds(200))
      }
    }
  }

  @Test func aFullProbeReplyCannotBlockTheEngineOrBeCutShort() async throws {
    try await withTemporaryFolder { folder in
      let binary = try InstanceEngineTests.binary(in: folder, script: #"exec cat "$0.reply""#)
      let file = binary.appendingPathExtension("reply")
      let word = Data("camera-facing".utf8)
      let answer = Data(repeating: 32, count: (64 << 10) - word.count) + word
      try answer.write(to: file)
      #expect(try EngineBinary.features(from: binary) == ["camera-facing"])
      try Data(String(repeating: "stats ", count: 257).utf8).write(to: file)
      #expect(throws: EngineError.replyTooLarge) { try EngineBinary.features(from: binary) }
      try (answer + Data([32])).write(to: file)
      let error = #expect(throws: PlayerError.self) {
        try EngineBinary.features(from: binary)
      }
      #expect(error?.message.contains("reply it couldn’t use") == true)
      #expect(error?.message.contains(RuntimeLabels.restartMac) == true)
      #expect(error?.message.contains("KiB") == false)
      let snapshot = try JSONEncoder().encode(SetupDiagnostics.snapshot)
      #expect(String(decoding: snapshot, as: UTF8.self).contains("--features reply exceeded 65536 bytes"))
    }
  }

  // Foundation on Linux doesn't call a process finished until its children are.
  #if canImport(Darwin)
  @Test(.timeLimit(.minutes(2))) func aProgramTheEngineLeftBehindDoesNotHoldUpTheAnswer() async throws {
    try await withTemporaryFolder { folder in
      let script = """
        end=50
        while [ -e "$0" ] && [ "$end" -gt 0 ]; do
          end=$((end - 1))
          sleep 1
        done &
        echo $! > "$0.child"
        echo camera-facing
        """
      let binary = try InstanceEngineTests.binary(in: folder, script: script)
      #expect(try EngineBinary.features(from: binary) == ["camera-facing"])
      // It still runs, so nothing waited for the pipe to close.
      let child = try #require(
        pid_t(
          String(contentsOfFile: binary.path + ".child", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
      // Removing the temporary folder ends the child without signalling a saved PID.
      #expect(kill(child, 0) == 0)
    }
  }
  #endif

  /// The helper ignores SIGTERM and waits for a line we never send. Only the kill can end it
  /// while Swift's workers are held.
  @Test func forceStopKillsWhileEverySwiftThreadIsHeld() async {
    await #expect(processExitsWith: .success) {
      try await RuntimeGatesTests().forceStopUnderLoad()
    }
  }

  private func forceStopUnderLoad() async throws {
    try await withTemporaryFolder { folder in
      let marker = folder.appending(path: "ready")
      let engine = Process()
      let input = Pipe()
      engine.standardInput = input
      engine.executableURL = URL(filePath: "/bin/sh")
      // Keep the shell's identity after it signals readiness. An exec here can race
      // the initial audit token lookup on macOS. The shell's read is a builtin.
      engine.arguments = [
        "-c", "trap '' TERM; printf '%s' \"$$\" > \"$0.new\" && mv \"$0.new\" \"$0\" && read line",
        marker.path,
      ]
      try launchProcess(engine)
      defer { try? input.fileHandleForWriting.close() }
      let held = try await bounded(.seconds(150)) {
        try await onOwnThread {
          _ = try waitForProcessID(in: marker)
          return whileSwiftThreadsAreHeld {
            EngineExit.request(engine, grace: .milliseconds(300))
            let deadline = ContinuousClock.now + .seconds(30)
            while engine.isRunning, ContinuousClock.now < deadline {
              usleep(10_000) // test-wait-ok This polls on its own thread.
            }
            return !engine.isRunning
          }
        }
      }
      try #require(held.value)
      #expect(held.throughout)
      #expect(engine.terminationReason == .uncaughtSignal && engine.terminationStatus == SIGKILL)
    }
  }

  /// The signal that follows the grace finds a helper that has gone. It must reach nothing else.
  @Test func aLateSignalForAHelperThatExitedReachesNothing() throws {
    // Each waits for a line. A shell started here can have SIGTERM blocked, so a line ends it.
    func waiting() throws -> (helper: Process, line: FileHandle) {
      let process = Process()
      let input = Pipe()
      process.executableURL = URL(filePath: "/bin/sh")
      process.arguments = ["-c", "read line; exit 7"]
      process.standardInput = input
      try launchProcess(process)
      return (process, input.fileHandleForWriting)
    }
    let gone = try waiting()
    let send = try #require(EngineExit.signals(for: gone.helper))
    try gone.line.write(contentsOf: Data("go\n".utf8))
    gone.helper.waitUntilExit()
    let other = try waiting()
    send(SIGKILL)
    // Had the late kill reached it, it would have ended by that and not by the line.
    try other.line.write(contentsOf: Data("go\n".utf8))
    other.helper.waitUntilExit()
    #expect(other.helper.terminationReason == .exit && other.helper.terminationStatus == 7)
  }

  @Test(.timeLimit(.minutes(1))) func forceStopEndsAnEngineThatIgnoresTheRequest() async throws {
    let engine = Process()
    engine.executableURL = URL(filePath: "/bin/sh")
    engine.arguments = ["-c", "trap '' TERM; echo ready; while :; do sleep 1; done"]
    let output = Pipe()
    engine.standardOutput = output
    try launchProcess(engine)
    #expect(try output.fileHandleForReading.read(upToCount: 6) == Data("ready\n".utf8))
    EngineExit.request(engine, grace: .milliseconds(200))
    while engine.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    #expect(engine.terminationReason == .uncaughtSignal && engine.terminationStatus == SIGKILL)
  }

  @Test func queryUsesOnlySuccessfulFeatureOutput() async throws {
    for status in [0, 1] {
      try await withTemporaryFolder { folder in
        let script = """
          [ "$1" = --features ] || exit 1
          echo "camera-facing return-free-memory"
          exit \(status)
          """
        let binary = try InstanceEngineTests.binary(in: folder, script: script)
        let words = try EngineBinary.features(from: binary)
        #expect(words == (status == 0 ? engine : []))
      }
    }
  }

  @Test func versionQueryReadsTheEngineIdentity() async throws {
    try await withTemporaryFolder { folder in
      let script = """
        [ "$1" = --version ] || exit 1
        echo "avo-vmm 1.2.3 developer"
        """
      let binary = try InstanceEngineTests.binary(in: folder, script: script)
      #expect(try EngineBinary.identity(from: binary)?.line == "avo-vmm 1.2.3 developer")
    }
  }
}
