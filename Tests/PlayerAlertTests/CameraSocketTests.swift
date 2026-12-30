import Darwin
import EngineClient
import Foundation
import Synchronization
import Testing

@testable import Emulatte

@Suite("Camera feed socket")
struct CameraSocketTests {
  private final class Feeds: ConnectionSource {
    private let clients = Mutex<[(OwnedDescriptor, @Sendable () -> Void)]>([])
    let opens = Mutex(0)

    func prepare(
      reply: String = "ok\n", onOpen: @escaping @Sendable () -> Void = {}
    ) throws -> FileHandle {
      let (client, peer) = try OwnedDescriptor.socketPair()
      let engine = FileHandle(fileDescriptor: try #require(peer.take()), closeOnDealloc: true)
      try engine.write(contentsOf: Data(reply.utf8))
      // Nothing follows the reply. A missing command or EOF must never block a test.
      try #require(shutdown(engine.fileDescriptor, Int32(SHUT_WR)) == 0)
      try #require(fcntl(engine.fileDescriptor, F_SETFL, O_NONBLOCK) == 0)
      clients.withLock { $0.append((client, onOpen)) }
      return engine
    }

    func begin(_ kind: ConnectionKind) -> Pending<OwnedDescriptor> {
      let pending = Pending<OwnedDescriptor>()
      opens.withLock { $0 += 1 }
      let next = clients.withLock { $0.isEmpty ? nil : $0.removeFirst() }
      if let (client, onOpen) = next, kind == .control {
        onOpen()
        pending.finish(.success(client))
      } else {
        pending.finish(.failure(.disconnected))
      }
      return pending
    }
  }

  @Test func aLostFeedRepeatsTheHandshakeAndTheWholeFrame() throws {
    let feeds = Feeds()
    let first = try feeds.prepare()
    let next = try feeds.prepare()
    let socket = CameraSocket()
    try #require(socket.connect(.passed(feeds)))
    let format = try #require(EngineCameraFormat(width: 640, height: 480, fps: 15))
    let jpeg = Data([0xff, 0xd8, 10, 0, 0xff, 0xd9])
    let frame = try EngineCommand.cameraFrame(.front, format: format, jpeg: jpeg)
    try #require(socket.write(frame))
    try first.close()
    try #require(socket.write(frame))
    socket.cancel()
    #expect(try next.readToEnd() == EngineCommand.cameraFeed + frame)
    #expect(feeds.opens.withLock { $0 } == 2)
  }

  @Test func anIntentionalStopNeverReopensTheFeed() throws {
    let feeds = Feeds()
    let engine = try feeds.prepare()
    let socket = CameraSocket()
    try #require(socket.connect(.passed(feeds)))
    socket.cancel()
    #expect(!socket.write(Data([1])))
    #expect(try engine.readToEnd() == EngineCommand.cameraFeed)
    #expect(feeds.opens.withLock { $0 } == 1)
  }

  @Test func stoppingDuringAReplacementClosesTheLateSocket() throws {
    let feeds = Feeds()
    let first = try feeds.prepare()
    let socket = CameraSocket()
    try #require(socket.connect(.passed(feeds)))
    try first.close()
    let next = try feeds.prepare(reply: "") { socket.cancel() }
    #expect(!socket.write(Data([1])))
    try #require(socket.cancelled)
    var byte: UInt8 = 0
    #expect(recv(next.fileDescriptor, &byte, 1, 0) == 0)
    withExtendedLifetime(socket) {}
  }

  @Test(arguments: [false, true])
  func aRejectedHandshakeStopsWithoutSendingVideo(reconnect: Bool) throws {
    let feeds = Feeds()
    let socket = CameraSocket()
    let first = try feeds.prepare(reply: reconnect ? "ok\n" : "error\n")
    let rejected: FileHandle
    if reconnect {
      try #require(socket.connect(.passed(feeds)))
      try first.close()
      rejected = try feeds.prepare(reply: "error\n")
      #expect(!socket.write(Data([1])))
    } else {
      rejected = first
      #expect(!socket.connect(.passed(feeds)))
    }
    #expect(!socket.write(Data([2])))
    socket.cancel()
    #expect(feeds.opens.withLock { $0 } == (reconnect ? 2 : 1))
    #expect(try rejected.readToEnd() == EngineCommand.cameraFeed)
  }
}
