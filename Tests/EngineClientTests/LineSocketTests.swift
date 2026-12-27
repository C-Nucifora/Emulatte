#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import EngineClient

@Suite("Engine control socket", .timeLimit(.minutes(1)))
struct LineSocketTests {
  private let path = FileManager.default.temporaryDirectory
    .appending(path: "ctl-\(UUID().uuidString.prefix(8)).sock").path

  private func acceptPeer(_ listener: Int32) throws -> Int32 {
    var peer: Int32
    repeat {
      peer = accept(listener, nil, nil)
    } while peer < 0 && errno == EINTR
    try #require(peer >= 0)
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    let size = socklen_t(MemoryLayout.size(ofValue: timeout))
    guard setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else {
      let code = errno
      close(peer)
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    return peer
  }

  @Test func wakingTheDisplayPressesAndReleasesWakeup() throws {
    let listener = try openControlSocket(at: path)
    defer {
      close(listener)
      unlink(path)
    }
    let control = try EngineControl(socketPath: path)
    defer { control.close() }
    let peer = try acceptPeer(listener)
    defer { close(peer) }

    control.wakeDisplay()
    #expect(try readLine(from: peer) == "key 143 1")
    #expect(try readLine(from: peer) == "key 143 0")
  }

  @Test func anUnterminatedOutputReplyCannotGrowWithoutBound() async throws {
    let commands = try await withControlPeer(
      at: path,
      script: { peer in
        let query = try readLine(from: peer)
        try writeAll(Data(repeating: 65, count: OutputLevel.replyBytes + 1), to: peer)
        let pause = try readLine(from: peer)
        try writeAll(Data("rest of rejected line\nok\n".utf8), to: peer)
        return [query, pause]
      },
      test: { control in
        try await #require(throws: EngineError.protocolViolation(line: "Reply too long")) {
          try await control.outputLevel()
        }
        try await control.perform(.pause)
      })
    #expect(commands == ["output-level", "pause"])
  }

  @Test func rejectedControlLineConsumesExactlyOneRequest() async throws {
    let listener = try openControlSocket(at: path)
    defer {
      close(listener)
      unlink(path)
    }
    let control = try EngineControl(socketPath: path)
    defer { control.close() }
    let peer = try acceptPeer(listener)
    defer { close(peer) }

    let (answers, sink) = AsyncStream.makeStream(of: EngineError?.self)
    for _ in 0..<3 {
      control.post(.pause) { answer in
        if case .failure(let error) = answer { sink.yield(error) } else { sink.yield(nil) }
      }
    }
    let full = "ok " + String(repeating: "x", count: (1 << 20) - 3)
    try writeAll(Data("\(full)\n\(full)x".utf8), to: peer)
    var iterator = answers.makeAsyncIterator()
    #expect(await iterator.next() == .some(nil))
    #expect(await iterator.next() == .some(.replyTooLarge))
    try writeAll(Data("discard this too\nok\n".utf8), to: peer)
    #expect(await iterator.next() == .some(nil))
  }

  @Test func oversizedEventsReportOnceAndLeaveTheStreamUsable() async throws {
    let listener = try openControlSocket(at: path)
    defer {
      close(listener)
      unlink(path)
    }
    let events = try EngineEvents(socketPath: path)
    defer { events.close() }
    let peer = try acceptPeer(listener)
    defer { close(peer) }
    let full = String(repeating: "x", count: 1 << 20)
    try writeAll(Data("ok\n\(full)\n\(full)x\n\(full)x\npaused\n".utf8), to: peer)
    var iterator = events.makeAsyncIterator()
    #expect(try await iterator.next() == .other(full))
    #expect(try await iterator.next() == .replyTooLarge)
    #expect(try await iterator.next() == .paused)
  }

  /// Counts the connections that somebody asked for.
  private final class Source: ConnectionSource {
    let asked = Mutex(0)
    func begin(_ kind: ConnectionKind) -> Pending<OwnedDescriptor> {
      asked.withLock { $0 += 1 }
      let pending = Pending<OwnedDescriptor>()
      pending.cancel()
      return pending
    }
  }

  @Test func anInvalidSubscriptionOpensNoConnection() throws {
    let listener = try openControlSocket(at: path)
    defer {
      close(listener)
      unlink(path)
    }
    #expect(throws: EngineError.self) {
      try EngineEvents(route: .socket(path), frames: .displays([-1]))
    }
    // Nobody has connected, so there is nobody to accept.
    try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
    #expect(accept(listener, nil, nil) == -1 && errno == EWOULDBLOCK)
    let source = Source()
    #expect(throws: EngineError.self) {
      try EngineEvents(route: .passed(source), frames: .displays([-1]))
    }
    #expect(source.asked.withLock { $0 } == 0)
  }

  @Test func anInvalidSubscriptionClosesTheConnectionItGot() throws {
    let (own, other) = try OwnedDescriptor.socketPair()
    let connection = EngineConnection(passed: try #require(own.take()))
    #expect(throws: EngineError.self) { try EngineEvents(connection, frames: .displays([-1])) }
    // The other end hears it at once. A number can be in use again by now.
    var byte: UInt8 = 0
    #expect(recv(other.descriptor, &byte, 1, Int32(MSG_DONTWAIT)) == 0)
  }

  @Test func aMalformedFeatureReplyFailsTheQuery() async throws {
    let command = try await withControlPeer(
      at: path,
      script: { peer in
        let command = try readLine(from: peer)
        try writeAll(Data("bad reply\n".utf8), to: peer)
        return command
      },
      test: { control in
        try await #require(throws: EngineError.protocolViolation(line: "bad reply")) {
          try await control.features()
        }
      })
    #expect(command == "features")
  }

  @Test func aSocketPathNeedsRoomForTheTerminator() {
    let full = String(repeating: "x", count: MemoryLayout.size(ofValue: sockaddr_un().sun_path))
    #expect(throws: EngineError.socketPathTooLong(full)) { try EngineControl(socketPath: full) }
  }

  @Test(arguments: [false, true])
  func closingDuringDeliveryStopsTheBatchAndKeepsTheFirstReason(thenThrow: Bool) async throws {
    let listener = try openControlSocket(at: path)
    defer {
      close(listener)
      unlink(path)
    }
    let lines = Mutex<[String]>([])
    let connection = Mutex<LineSocket?>(nil)
    let (ends, sink) = AsyncStream.makeStream(of: EngineError.self)
    let socket = LineSocket(
      connection: try EngineConnection(socketPath: path),
      onLine: { line throws(EngineError) in
        lines.withLock { $0.append(line) }
        connection.withLock { $0 }?.close()
        if thenThrow { throw .protocolViolation(line: line) }
      },
      onEnd: { reason in
        sink.yield(reason)
        sink.finish()
      })
    connection.withLock { $0 = socket }
    defer {
      connection.withLock { $0 = nil }
      socket.close()
    }
    let peer = try acceptPeer(listener)
    defer { close(peer) }

    try writeAll(Data("one\ntwo\n".utf8), to: peer)
    var iterator = ends.makeAsyncIterator()
    #expect(await iterator.next() == .closed)
    #expect(lines.withLock { $0 } == ["one"])
  }

  @Test func closeReleasesTheConnectedSocket() async throws {
    let listener = try openControlSocket(at: path)
    defer {
      close(listener)
      unlink(path)
    }
    let control = try EngineControl(socketPath: path)
    // A closed descriptor can immediately be reused by a different socket.
    func connected(_ fd: Int32) -> Bool {
      var address = sockaddr_un()
      var length = socklen_t(MemoryLayout.size(ofValue: address))
      let result = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getpeername(fd, $0, &length)
        }
      }
      guard result == 0, address.sun_family == AF_UNIX else { return false }
      return withUnsafeBytes(of: address.sun_path) { bytes in
        bytes.prefix { $0 != 0 }.elementsEqual(path.utf8)
      }
    }
    let entries = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd")
    let fd = try #require(entries.compactMap { Int32($0) }.first(where: connected))
    control.close()
    // The write queue closes the descriptor after the read source cancels.
    let deadline = ContinuousClock.now + .seconds(5)
    while connected(fd), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!connected(fd))
  }

  @Test func aFailedConnectionReleasesItsDescriptor() throws {
    #expect(throws: EngineError.cannotConnect(path: path, code: ENOENT)) {
      try EngineControl(socketPath: path)
    }

    // A second connect on a socket pair fails. Its peer sees EOF on close
    // even if another thread immediately reuses the descriptor.
    var pair: [Int32] = [-1, -1]
    do {
      let descriptor = try LineSocket.connect(to: path) { domain, type, protocolNumber in
        guard socketpair(domain, type, protocolNumber, &pair) == 0 else { return -1 }
        return pair[0]
      }
      close(descriptor)
      Issue.record("Connected an already connected socket")
    } catch EngineError.cannotConnect {}
    try #require(pair[1] >= 0)
    defer { close(pair[1]) }
    var byte: UInt8 = 0
    #expect(recv(pair[1], &byte, 1, Int32(MSG_DONTWAIT)) == 0)
  }
}
