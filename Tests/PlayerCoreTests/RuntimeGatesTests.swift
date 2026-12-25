import EngineClient
import Foundation
import Testing

@testable import PlayerCore

@Suite("Engine and image capabilities")
struct RuntimeGatesTests {
  private let instance = UUID()
  private let engine: Set<String> = ["camera-facing", "return-free-memory"]
  private let image: Set<String> = ["external-camera", "keyboard", "virtio-balloon"]

  @Test func instanceKeepsItsOwnImageReportAndPreference() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var state = InstanceFeatures.load(instance, defaults: defaults)
    #expect(state.image.isEmpty)
    #expect(!state.returnFreeMemory)
    state.image = image
    state.save(instance, defaults: defaults)
    #expect(InstanceFeatures.load(instance, defaults: defaults) == state)
    #expect(RuntimeGates.bootOptions(
      for: instance, engine: engine, cameraAuthorized: true, defaults: defaults
    ).arguments.isEmpty)

    state.returnFreeMemory = true
    state.save(instance, defaults: defaults)
    #expect(InstanceFeatures.load(instance, defaults: defaults) == state)
    #expect(InstanceFeatures.load(UUID(), defaults: defaults) == InstanceFeatures())
    state.image = []
    state.save(instance, defaults: defaults)
    #expect(InstanceFeatures.load(instance, defaults: defaults) == state)
    #expect(RuntimeGates.bootOptions(
      for: instance, engine: engine, cameraAuthorized: true, defaults: defaults
    ).arguments.isEmpty)
  }

  @Test func eachFlagNeedsBothWordsAndConsent() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    CameraSettings(enabled: true, facing: .back).save(instance, defaults: defaults)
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
        state.save(instance, defaults: defaults)
        let gates = RuntimeGates(engine: binary.words, image: guest.words)
        let camera = binary.camera && guest.camera
        let memory = binary.memory && guest.memory
        #expect(gates.camera == camera)
        #expect(gates.memoryReturn == memory)
        for authorized in [false, true] {
          let options = RuntimeGates.bootOptions(
            for: instance, engine: binary.words, cameraAuthorized: authorized, defaults: defaults)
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
