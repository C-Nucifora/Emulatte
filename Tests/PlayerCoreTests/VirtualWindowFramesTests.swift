import Foundation
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

/// A synchronous socket with a scriptable pause between any two reads.
private final class FrameGuest: VirtualFrameSocket {
  enum Failure: Error { case disconnected, unexpectedMessage }

  private struct Request: Decodable {
    let v: Int
    let op: String
    let window: Int64
    let generation: Int64
    let session: String?
    let sequence: Int64?
  }

  private struct State {
    var replies: [Data] = []
    var attached = false
    var releases: [Int64] = []
    var closed = false
  }

  let id: VirtualWindowID
  private let failRelease: Bool
  private let state = Mutex(State())
  private let available = DispatchSemaphore(value: 0)
  private let waiting = AsyncStream.makeStream(of: Int.self)
  let idle = DispatchSemaphore(value: 0)

  init(_ id: VirtualWindowID, failRelease: Bool = false) {
    self.id = id
    self.failRelease = failRelease
  }

  var releases: [Int64] { state.withLock { $0.releases } }
  var closed: Bool { state.withLock { $0.closed } }

  func connect(path: String) throws {
    guard path == "vsock.sock" else { throw Failure.unexpectedMessage }
  }

  func write(_ data: Data) throws {
    let message = try JSONDecoder().decode(Request.self, from: data.dropFirst(4))
    guard message.v == 1, message.window == id.window, message.generation == id.generation else {
      throw Failure.unexpectedMessage
    }
    try state.withLock { state in
      guard !state.closed else { throw Failure.disconnected }
      if state.attached {
        guard message.op == "vdm.release", message.session == nil,
          let sequence = message.sequence
        else { throw Failure.unexpectedMessage }
        state.releases.append(sequence)
        if failRelease { throw Failure.disconnected }
      } else {
        guard message.op == "vdm.frames", message.session == id.session.uuidString.lowercased(),
          message.sequence == nil
        else { throw Failure.unexpectedMessage }
        state.attached = true
      }
    }
  }

  func read(_ size: Int) throws -> Data {
    if state.withLock({ $0.replies.isEmpty }) {
      waiting.continuation.yield(size)
      idle.signal()
    }
    available.wait()
    return try state.withLock { state in
      guard !state.closed, !state.replies.isEmpty else { throw Failure.disconnected }
      let data = state.replies.removeFirst()
      guard data.count == size else { throw Failure.disconnected }
      return data
    }
  }

  func cancel() {
    state.withLock { $0.closed = true }
    waiting.continuation.finish()
    available.signal()
    idle.signal()
  }

  func waitingFor() async throws -> Int? {
    try await bounded { [waiting] in await waiting.stream.first { _ in true } }
  }

  func send(_ data: Data) {
    state.withLock { $0.replies.append(data) }
    available.signal()
  }

  func reply(_ fields: String) {
    let body = Data(
      """
      {"v":1,"ok":true,"window":\(id.window),"generation":\(id.generation),\(fields)}
      """.utf8)
    send(withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) })
    send(body)
  }

  func ready() { reply(#""event":"ready""#) }

  func header(_ sequence: Int64) {
    reply(
      """
      "event":"FRAME","sequence":\(sequence),"width":2,"height":2,
      "format":"RGBA8888","resource":0,"bytes":16
      """)
  }

  func picture(_ sequence: Int64) {
    header(sequence)
    // The simulator's first nonblank image. Red tracks x, green tracks y.
    send(Data([40, 90, 215, 255, 41, 90, 214, 255, 40, 91, 215, 255, 41, 91, 214, 255]))
  }
}

@MainActor
@Suite("Virtual window frame connections", .timeLimit(.minutes(1)))
struct VirtualWindowFramesTests {
  private let id = VirtualWindowID(session: UUID(), window: 0, generation: 7)

  @Test func releasesBeforeDeliveryAndKeepsAPrivatePicture() async throws {
    let guest = FrameGuest(id)
    guest.ready()
    guest.picture(2)
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2, bytesPerRow: 12)
    var ready = false
    var saved: VirtualWindowFrame?
    try await owner.run(
      socket: guest, path: "vsock.sock", onReady: { ready = true },
      onFrame: { frame in
        #expect(ready)
        #expect(guest.releases == [2])
        saved = frame
        owner.retire()
      })
    #expect(guest.closed)
    let frame = try #require(saved)
    #expect(frame.id == id && frame.sequence == 2 && frame.bytesPerRow == 12)
    #expect(
      frame.bgra
        == Data([
          215, 90, 40, 255, 214, 90, 41, 255, 0, 0, 0, 0,
          215, 91, 40, 255, 214, 91, 41, 255, 0, 0, 0, 0,
        ]))
    await #expect(throws: VirtualWindowFrameError.retired) {
      try await owner.run(
        socket: FrameGuest(id), path: "vsock.sock", onReady: {}, onFrame: { _ in })
    }
  }

  @Test func dropsAndReleasesOldSequencesAcrossReattachment() async throws {
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    let first = FrameGuest(id)
    first.ready()
    first.picture(9)
    var delivered = [Int64]()
    await #expect(throws: VirtualWindowFrameError.ended) {
      try await owner.run(
        socket: first, path: "vsock.sock", onReady: {},
        onFrame: { frame in
          delivered.append(frame.sequence)
          first.cancel()
        })
    }
    let second = FrameGuest(id)
    second.ready()
    for sequence: Int64 in [8, 9, 12] { second.picture(sequence) }
    try await owner.run(
      socket: second, path: "vsock.sock", onReady: {},
      onFrame: { frame in
        delivered.append(frame.sequence)
        if frame.sequence == 12 {
          for sequence: Int64 in [12, 11, 16] { second.picture(sequence) }
        } else if frame.sequence == 16 {
          owner.retire()
        }
      })
    #expect(delivered == [9, 12, 16])
    #expect(first.releases == [9])
    #expect(second.releases == [8, 9, 12, 12, 11, 16])
  }

  @Test func resizeDrainsAnAcceptedFrameOnItsOriginalSocket() async throws {
    let old = try VirtualWindowFrames(id: id, width: 2, height: 2)
    let guest = FrameGuest(id)
    guest.ready()
    guest.header(67)
    let reading = Task {
      try await old.run(
        socket: guest, path: "vsock.sock", onReady: {},
        onFrame: { _ in Issue.record("The retired window presented a frame.") })
    }
    defer {
      reading.cancel()
      guest.cancel()
    }
    try #require(try await guest.waitingFor() == 16)
    old.retire()
    #expect(!guest.closed && guest.releases.isEmpty)

    let resized = VirtualWindowID(session: id.session, window: id.window, generation: 12)
    let current = try VirtualWindowFrames(id: resized, width: 2, height: 2)
    let newGuest = FrameGuest(resized)
    newGuest.ready()
    newGuest.picture(1)
    try await current.run(
      socket: newGuest, path: "vsock.sock", onReady: {},
      onFrame: { frame in
        #expect(frame.id == resized && frame.sequence == 1)
        guest.send(Data(count: 16))
        current.retire()
      })
    try await bounded { @MainActor in try await reading.value }
    #expect(guest.closed && guest.releases == [67])
    #expect(newGuest.closed && newGuest.releases == [1])
  }

  @Test func retirementReportsAFailedReleaseWithoutRetrying() async throws {
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    let guest = FrameGuest(id, failRelease: true)
    guest.ready()
    guest.header(4)
    let reading = Task {
      try await owner.run(
        socket: guest, path: "vsock.sock", onReady: {},
        onFrame: { _ in Issue.record("Presented after a failed release.") })
    }
    defer {
      reading.cancel()
      guest.cancel()
    }
    try #require(try await guest.waitingFor() == 16)
    owner.retire()
    guest.send(Data(count: 16))
    let result = try await bounded { @MainActor in await reading.result }
    #expect(throws: FrameGuest.Failure.disconnected) { try result.get() }
    #expect(guest.closed && guest.releases == [4])
  }

  @Test(arguments: [false, true])
  func cancellationInterruptsReadyAndPixelReads(payload: Bool) async throws {
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    let guest = FrameGuest(id)
    if payload {
      guest.ready()
      guest.header(3)
    }
    let reading = Task {
      try await owner.run(
        socket: guest, path: "vsock.sock", onReady: {},
        onFrame: { _ in Issue.record("Presented an incomplete frame.") })
    }
    defer {
      reading.cancel()
      guest.cancel()
    }
    try #require(try await guest.waitingFor() == (payload ? 16 : 4))
    await #expect(throws: VirtualWindowFrameError.alreadyRunning) {
      try await owner.run(
        socket: FrameGuest(id), path: "vsock.sock", onReady: {}, onFrame: { _ in })
    }
    reading.cancel()
    let result = try await bounded { @MainActor in await reading.result }
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(guest.closed && guest.releases.isEmpty)
  }

  @Test func incompletePayloadClosesWithoutReleaseOrPresentation() async throws {
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    let guest = FrameGuest(id)
    guest.ready()
    guest.header(5)
    guest.send(Data(count: 15))
    await #expect(throws: FrameGuest.Failure.disconnected) {
      try await owner.run(
        socket: guest, path: "vsock.sock", onReady: {},
        onFrame: { _ in Issue.record("Presented an incomplete frame.") })
    }
    #expect(guest.closed && guest.releases.isEmpty)

    let next = FrameGuest(id)
    next.ready()
    next.picture(5)
    next.picture(6)
    try await owner.run(
      socket: next, path: "vsock.sock", onReady: {},
      onFrame: { frame in
        #expect(frame.sequence == 6)
        owner.retire()
      })
    #expect(next.releases == [5, 6])
  }

  @Test func anActivityChangeDiscardsAQueuedPictureWithoutRetiringTheDisplay() async throws {
    let guest = FrameGuest(id)
    guest.ready()
    guest.picture(1)
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    var delivered = [Int64]()
    try await owner.run(
      socket: guest, path: "vsock.sock",
      onReady: {
        // Wait until picture 1 is queued, then let its callback run before sending picture 2.
        guest.idle.wait()
        owner.discardPendingFrames()
        DispatchQueue.main.async { guest.picture(2) }
      },
      onFrame: { frame in
        delivered.append(frame.sequence)
        if frame.sequence == 2 { owner.retire() }
      })
    #expect(delivered == [2])
    #expect(guest.releases == [1, 2])
  }

  @Test func disconnectClearsPicturesQueuedForDelivery() async throws {
    let guest = FrameGuest(id)
    guest.ready()
    guest.picture(1)
    guest.send(Data())  // EOF in place of the next length.
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    await #expect(throws: VirtualWindowFrameError.ended) {
      try await owner.run(
        socket: guest, path: "vsock.sock", onReady: { guest.idle.wait() },
        onFrame: { _ in Issue.record("Delivered a picture after disconnect.") })
    }
    #expect(guest.closed && guest.releases == [1])
  }

  @Test(arguments: [false, true])
  func demandsExactlyOneReadyBeforeFrames(duplicate: Bool) async throws {
    let guest = FrameGuest(id)
    if duplicate {
      guest.ready()
      guest.ready()
    } else {
      guest.picture(1)
    }
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    await #expect(throws: VirtualWindowFrameError.invalidReply) {
      try await owner.run(
        socket: guest, path: "vsock.sock", onReady: {},
        onFrame: { _ in Issue.record("Presented a frame on a malformed stream.") })
    }
    #expect(guest.closed && guest.releases.isEmpty)
  }

  @Test(arguments: [false, true])
  func aSlowConsumerGetsOnlyTheLatestLivePicture(retire: Bool) async throws {
    let owner = try VirtualWindowFrames(id: id, width: 2, height: 2)
    let guest = FrameGuest(id)
    guest.ready()
    for sequence: Int64 in 1...3 { guest.picture(sequence) }
    var presented = [Int64]()
    try await owner.run(
      socket: guest, path: "vsock.sock",
      onReady: {
        // Hold the main actor until the worker is waiting for another header.
        guest.idle.wait()
        #expect(guest.releases == [1, 2, 3])
        if retire { owner.retire() }
      },
      onFrame: { frame in
        presented.append(frame.sequence)
        owner.retire()
      })
    #expect(presented == (retire ? [] : [3]))
  }
}

#if os(macOS)
  @Suite("Virtual window guest socket", .timeLimit(.minutes(1)))
  struct VirtualWindowFrameSocketTests {
    @Test func reconnectUsesAFreshHandshakeAndReleasesOnTheSameConnection() async throws {
      let id = VirtualWindowID(session: UUID(), window: 42, generation: 7)
      let connections = Mutex(0)
      try await withTemporaryFolder { runtime in
        try await withGuest(
          in: runtime, connections: 2,
          script: { guest in
            let first = connections.withLock {
              $0 += 1
              return $0 == 1
            }
            try guest.expectRequest([
              "v": 1, "op": "vdm.frames", "window": 42, "generation": 7,
              "session": id.session.uuidString.lowercased(),
            ])
            try guest.reply(#"{"v":1,"ok":true,"event":"ready","window":42,"generation":7}"#)
            for sequence in first ? [9] : [9, 12] {
              try guest.reply(
                """
                {"v":1,"ok":true,"event":"FRAME","window":42,"generation":7,"sequence":\(sequence),
                "width":1,"height":1,"format":"RGBA8888","resource":0,"bytes":4}
                """)
              try guest.write(Data([40]))
              try guest.write(Data([90, 215, 0]))
              try guest.expectRequest([
                "v": 1, "op": "vdm.release", "window": 42, "generation": 7, "sequence": sequence,
              ])
            }
            if !first { try guest.waitForClose() }
          },
          test: { client in
            let owner = try await VirtualWindowFrames(id: id, width: 1, height: 1)
            await #expect(throws: VirtualWindowFrameError.ended) {
              try await owner.run(client: client, onReady: {}, onFrame: { _ in })
            }
            try await owner.run(
              client: client, onReady: {},
              onFrame: { frame in
                #expect(frame.sequence == 12)
                #expect(frame.bgra == Data([215, 90, 40, 255]))
                owner.retire()
              })
          })
      }
    }
  }
#endif
