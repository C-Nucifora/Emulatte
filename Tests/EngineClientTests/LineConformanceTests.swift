import Foundation
import Synchronization
import Testing

@testable import EngineClient

@Suite("Engine line formats")
struct LineConformanceTests {
  @Test func requiredStatsCounters() throws {
    let counters = ["disk.flushes=1", "disk.flush_us=2", "disk.syncs=3", "net.tcp=4", "net.udp=5"]
    let stats = try EngineStats(body: counters.joined(separator: " "))
    #expect([stats.flushes, stats.flushMicroseconds, stats.syncs, stats.tcp, stats.udp] == [1, 2, 3, 4, 5])
    for index in counters.indices {
      var rest = counters
      let pair = rest.remove(at: index)
      let name = pair.prefix { $0 != "=" }
      for fields in [rest, rest + ["\(name)="], rest + ["\(name)=text"], counters + [pair]] {
        let body = fields.joined(separator: " ")
        #expect(throws: EngineError.protocolViolation(line: "ok \(body)")) {
          try EngineStats(body: body)
        }
      }
    }
  }

  @Test(arguments: [-1, 0, 1, 14, 15, 16])
  func displayNumbers(_ display: Int) throws {
    let line = "frame \(display) 1"
    let off = "frames-off \(display)"
    if (0...15).contains(display) {
      #expect(try EngineEvent(line: line) == .frame(display: display, sequence: 1))
      #expect(try EngineEvent(line: off) == .framesOff(display: display))
    } else {
      #expect(throws: EngineError.protocolViolation(line: line)) { try EngineEvent(line: line) }
      #expect(throws: EngineError.protocolViolation(line: off)) { try EngineEvent(line: off) }
    }
  }

  @Test(arguments: [
    "frame 0 1", "frames-off 0", "resumed 0", "camera 1 off",
    "frames 0 1 1 1 4 0 shm:/video",
    "surface 1 0 1 13519D1E-3988-4BAC-A4DD-C00199870EDB 1 0",
    "surfaces 1 0 1 13519D1E-3988-4BAC-A4DD-C00199870EDB 123 64 64 256",
  ])
  func eventsRequireAllTheirFields(_ line: String) throws {
    let event = try EngineEvent(line: line)
    #expect(event != .other(line))
    for space in line.indices where line[space] == " " {
      let prefix = String(line[..<space])
      #expect(throws: EngineError.protocolViolation(line: prefix)) { try EngineEvent(line: prefix) }
    }
  }

  @Test(arguments: [14, 15, 16, 29, 30, 31])
  func cameraModes(_ fps: Int) throws {
    for (width, height) in [(640, 480), (1280, 720), (1920, 1080)] {
      let line = "camera 0 on \(width) \(height) \(fps)"
      if fps == 15 || fps == 30 {
        let mode = try #require(EngineCameraFormat(width: width, height: height, fps: fps))
        #expect(try EngineEvent(line: line) == .camera(.back, mode))
      } else {
        #expect(throws: EngineError.protocolViolation(line: line)) { try EngineEvent(line: line) }
      }
    }
  }

  @Test(arguments: ["-0.01", "0", "0.01", "0.99", "1", "1.01"])
  func playbackGain(_ value: String) throws {
    let actual = OutputLevel(reply: "gain=\(value) mute=on")
    if value == "-0.01" || value == "1.01" {
      #expect(actual == nil)
    } else {
      let gain = try #require(Double(value))
      #expect(actual == OutputLevel(gain: gain, muted: true))
    }
  }

  @Test(arguments: ["", "gain=1", "mute=on", "gain=one mute=on", "gain=1 mute=off mute=on"])
  func malformedPlaybackReply(_ body: String) {
    #expect(OutputLevel(reply: body) == nil)
  }

  @Test(arguments: [65_535, 65_536, 65_537])
  func playbackReplyBudget(_ bytes: Int) throws {
    let queue = ReplyQueue()
    let reply = Mutex<Result<String, EngineError>?>(nil)
    try queue.expect(OutputLevel.query, { result in reply.withLock { $0 = result } }) { _ in }
    if bytes <= 65_536 {
      #expect(queue.keepLine(bytes: bytes))
      #expect(reply.withLock { $0 } == nil)
    } else {
      #expect(!queue.keepLine(bytes: bytes))
      #expect(reply.withLock { $0 } == .failure(.protocolViolation(line: "Reply too long")))
    }
  }

  @Test func identityAndCapabilities() throws {
    for variant in ["release", "developer"] {
      let line = "avo-vmm 1.2.3+build \(variant)"
      #expect(EngineIdentity(line: "[vmm] \(line)\n")?.line == line)
    }
    for line in ["", "avo-vmm", "avo-vmm 1", "avo-vmm release", "avo-vmm 1 release release"] {
      #expect(EngineIdentity(line: line) == nil)
    }
    #expect(try EngineQuery.capabilities("  ") == [])
    #expect(try EngineQuery.capabilities("output-gain\tstats stats") == ["output-gain", "stats"])
  }
}
