import EngineClient
import Foundation
import Testing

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

  @Test func instanceKeepsItsOwnImageReportAndPreference() throws {
    try withInstance { instance, store in try keepsItsOwn(instance, store) }
  }

  private func keepsItsOwn(_ instance: UUID, _ store: InstanceStore) throws {
    var state = InstanceFeatures.load(instance, store: store)
    #expect(state.image.isEmpty)
    #expect(!state.returnFreeMemory)
    state.image = image
    state.save(instance, store: store)
    #expect(InstanceFeatures.load(instance, store: store) == state)
    #expect(RuntimeGates.bootOptions(
      for: instance, engine: engine, cameraAuthorized: true, store: store
    ).arguments.isEmpty)

    state.returnFreeMemory = true
    state.save(instance, store: store)
    #expect(InstanceFeatures.load(instance, store: store) == state)
    #expect(InstanceFeatures.load(UUID(), store: store) == InstanceFeatures())
    // The settings are in the instance's own record, beside the engine's files.
    let record = try #require(try InstanceRecord.read(in: store.directory(instance)))
    #expect(record.setting("features", as: InstanceFeatures.self) == state)
    // Another instance has its own.
    let other = try store.create(release: nil).id
    #expect(InstanceFeatures.load(other, store: store) == InstanceFeatures())
    state.image = []
    state.save(instance, store: store)
    #expect(InstanceFeatures.load(instance, store: store) == state)
    #expect(RuntimeGates.bootOptions(
      for: instance, engine: engine, cameraAuthorized: true, store: store
    ).arguments.isEmpty)
  }

  @Test func olderInstancesKeepTheirSettingsAndStartWithLocalAccessOff() throws {
    try withInstance { instance, store in
      let old = #"{"image":["virtio-balloon"],"returnFreeMemory":true}"#
      let features = try JSONDecoder().decode(JSONValue.self, from: Data(old.utf8))
      store.save(features, as: "features", of: instance)
      let saved = InstanceFeatures.load(instance, store: store)
      #expect(saved.image == ["virtio-balloon"])
      #expect(saved.returnFreeMemory)
      #expect(!saved.allowLocalNetwork)
    }
  }

  @Test func localAccessNeedsEngineSupportAndConsentForThisInstance() throws {
    try withInstance { instance, store in
      let other = try store.create(release: nil).id
      var state = InstanceFeatures.load(instance, store: store)
      #expect(!state.allowLocalNetwork)
      for allowed in [false, true, false] {
        state.allowLocalNetwork = allowed
        state.save(instance, store: store)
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
    CameraSettings(enabled: true, facing: .back).save(instance, store: store)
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
        state.save(instance, store: store)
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
      let binary = folder.appending(path: "avo-vmm")
      let script = """
        #!/bin/sh
        : > "$0.started"
        sleep 50
        echo camera-facing
        """
      try Data(script.utf8).write(to: binary)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
      let query = Task.detached { EngineBinary.features(from: binary) }
      while !FileManager.default.fileExists(atPath: binary.path + ".started") {
        try await Task.sleep(for: .milliseconds(10))
      }
      query.cancel()
      // Without the cancel, this waits for the engine and gets its word.
      #expect(await query.value.isEmpty)
    }
  }

  @Test func queryUsesOnlySuccessfulFeatureOutput() async throws {
    try await withTemporaryFolder { folder in
      let binary = folder.appending(path: "avo-vmm")
      for status in [0, 1] {
        let script = """
          #!/bin/sh
          [ "$1" = --features ] || exit 1
          echo "camera-facing return-free-memory"
          exit \(status)
          """
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let words = EngineBinary.features(from: binary)
        #expect(words == (status == 0 ? engine : []))
      }
    }
  }

  @Test func versionQueryReadsTheEngineIdentity() async throws {
    try await withTemporaryFolder { folder in
      let binary = folder.appending(path: "avo-vmm")
      let script = """
        #!/bin/sh
        [ "$1" = --version ] || exit 1
        echo "avo-vmm 1.2.3 developer"
        """
      try Data(script.utf8).write(to: binary)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
      #expect(EngineBinary.identity(from: binary)?.line == "avo-vmm 1.2.3 developer")
    }
  }
}
