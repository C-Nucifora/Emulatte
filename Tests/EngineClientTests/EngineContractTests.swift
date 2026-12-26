import Foundation
import Testing

@testable import EngineClient

private struct Contract: Decodable {
  struct Feature: Decodable {
    let status: String
    let variants: [String]
  }

  struct Line: Decodable {
    let args: [String]
    let app: String?
  }

  let engineStages: [String]
  let samples: [String: String]
  let variants: [String: String]
  let features: [String: Feature]
  let commands: [String: Line]
  let events: [String: Line]

  static func load() throws -> Self {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = root.appendingPathComponent("Tools/Engine/contract.json")
    return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
  }

  /// Exercise each form with all optional fields, one repeated field and the first alternative.
  func examples(_ entries: [String: Line]) -> [String] {
    entries.filter { $0.value.app == "main" }.flatMap { name, line in
      line.args.map { form in
        let fields = form.split(separator: " ").map { token -> String in
          let key = token.trimmingCharacters(in: CharacterSet(charactersIn: "?*+"))
          return samples[key] ?? String(key.prefix { $0 != "|" })
        }
        return ([name] + fields).joined(separator: " ")
      }
    }
  }
}

@Suite("Engine contract")
struct EngineContractTests {
  private let contract: Contract
  private let generation: SurfaceGeneration

  init() throws {
    contract = try Contract.load()
    let value = try #require(contract.samples["<pool>"])
    let pool = try #require(UUID(uuidString: value))
    generation = SurfaceGeneration(window: 2, generation: 3, pool: pool)
  }

  @Test func commands() throws {
    var pad = GamepadReport()
    pad.buttons = .b
    pad.leftX = -1
    pad.leftY = 1
    pad.rightY = 0.5
    pad.leftTrigger = 1
    pad.rightTrigger = 0.5
    pad.hatX = -1
    pad.hatY = 1
    let value = try #require(contract.samples["<session>"])
    let session = try #require(UUID(uuidString: value))
    let commands: [EngineCommand] = [
      .display(2, width: 640, height: 480, refreshRate: 75), .displayOff(2),
      .key(code: 30, isDown: false), .gamepad(pad),
      .touch(display: 2, contacts: [.init(id: 4, x: 0, y: 1)]),
      .location(
        .init(latitude: -27, longitude: 153, altitude: 12, accuracy: 4, speed: 2, bearing: 90)),
      .locationOff, .microphone(true),
      .motion(acceleration: [1, 2, 3], gyroscope: [4, 5, 6], magnetic: [7, 8, 9]),
      .motionOff, .pause, .resume,
      .surface(.enable(window: 2, session: session)), .surface(.accept(generation)),
      .surface(.release(.init(id: generation, sequence: 7, slot: 1))),
      .surface(.refresh(generation)), .surface(.fallback(generation)),
    ]
    var lines = try commands.map { try $0.encoded() }
    lines += try [FrameSubscription.all, .displays([]), .displays([2])].map { try $0.encoded() }
    lines += [
      EngineQuery.features.rawValue, EngineQuery.stats.rawValue,
      OutputLevel.query, OutputLevel.Change.volume(0.5).command, OutputLevel.Change.mute(true).command,
      String(decoding: EngineCommand.cameraFeed, as: UTF8.self).trimmingCharacters(in: .newlines),
    ]
    #expect(lines.sorted() == contract.examples(contract.commands).sorted())
  }

  @Test func events() throws {
    let expected: [EngineEvent] = [
      .layout(
        .init(
          display: 2, generation: 3, width: 640, height: 480, bytesPerRow: 2560,
          pixelFormat: .bgra, sharedMemoryName: "/avo.42.2.3")),
      .frame(display: 2, sequence: 7), .framesOff(display: 2),
      .surfacePool(.init(id: generation, producer: 42, width: 640, height: 480, bytesPerRow: 2560)),
      .surfaceFrame(.init(id: generation, sequence: 7, slot: 1)),
      .camera(.back, .init(width: 640, height: 480, fps: 15)), .camera(.back, nil),
      .paused, .resumed(after: .milliseconds(317)),
      .other("audio playback 8 shm:/avo.42.2.3"), .other("disk full on"),
      .other("gpu active Apple M3"), .other("gpu context"), .other("gpu first-frame 2"),
      .other("gpu stalled 317"),
    ]
    var remaining = expected
    for line in contract.examples(contract.events) {
      let event = try EngineEvent(line: line)
      let index = try #require(remaining.firstIndex(of: event), "Unexpected event: \(line)")
      remaining.remove(at: index)
    }
    #expect(remaining.isEmpty)
  }

  @Test func variantsAndFeatures() throws {
    #expect(EngineCommand.motionFeature == "motion")
    #expect(EngineStats.feature == EngineQuery.stats.rawValue)
    for (binary, variant) in contract.variants {
      let identity = try #require(EngineIdentity(line: "avo-vmm 0.1.0 \(variant)"))
      #expect(identity.variant == variant)
      var words = Set<String>()
      for stage in contract.engineStages {
        words.formUnion(contract.features.filter {
          $0.value.status == stage && $0.value.variants.contains(binary)
        }.keys)
        let reply = words.sorted().joined(separator: " ")
        #expect(try EngineQuery.capabilities(reply) == words)
      }
    }
  }
}
