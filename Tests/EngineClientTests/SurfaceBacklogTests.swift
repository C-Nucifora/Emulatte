import Foundation
import Testing
import TestSupport

@testable import EngineClient

@Suite("Surface events under backlog", .timeLimit(.minutes(1)))
struct SurfaceBacklogTests {
  @Test func closingDropsQueuedEventsAndEndsNormally() async throws {
    let mailbox = EventMailbox(command: "subscribe")
    try mailbox.receive("ok")
    try mailbox.receive("paused")
    mailbox.end(.closed)
    let next = try await bounded { await withCheckedContinuation { mailbox.take($0) } } // test-wait-ok The enclosing bounded call ends this.
    #expect(next == .success(nil))
  }

  @Test func aWaitingReaderReceivesTheDisconnectError() async throws {
    let mailbox = EventMailbox(command: "subscribe")
    let next = try await bounded {
      await withCheckedContinuation { reader in // test-wait-ok The enclosing bounded call ends this.
        mailbox.take(reader)
        mailbox.end(.disconnected)
      }
    }
    #expect(next == .failure(.disconnected))
  }

  @Test func everyLeaseSurvivesWhileRingWakeupsCoalesce() async throws {
    let id = SurfaceGeneration(window: 1, generation: 1, pool: UUID())
    let offer = EngineSurfacePool(id: id, producer: 123, width: 64, height: 64, bytesPerRow: 256)
    let frames = (1...3000).map {
      EngineSurfaceFrame(id: id, sequence: UInt64($0), slot: $0 % 3)
    }
    // Nothing reads while these arrive.
    let mailbox = EventMailbox(command: "subscribe")
    try mailbox.receive("ok")
    try mailbox.receive(offer.line)
    for frame in frames {
      try mailbox.receive("frame 1 \(frame.sequence)")
      try mailbox.receive(frame.line)
    }
    mailbox.end(.disconnected)

    let events = try await bounded {
      var events = [EngineEvent]()
      while case .success(let event?) = await withCheckedContinuation({ mailbox.take($0) }) {
        try Task.checkCancellation()
        events.append(event)
      }
      return events
    }
    let leases = events.compactMap { event -> EngineSurfaceFrame? in
      if case .surfaceFrame(let frame) = event { frame } else { nil }
    }
    #expect(events.first == .surfacePool(offer))
    #expect(leases == frames)
    #expect(events.count == frames.count + 2)
    #expect(events.contains(.frame(display: 1, sequence: 3000)))
  }
}
