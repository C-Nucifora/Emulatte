#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Synchronization
import Testing

@testable import EngineClient

/// The manager keeps its copy of a connection until the launcher has it, because
/// macOS destroys a socket in transit whose sender has closed it.
@Suite("Handing over a connection", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct HandOverTests {
  /// The other end of each connection that a manager has made.
  private final class FarEnds: Sendable {
    let all = Mutex<[OwnedDescriptor]>([])
  }

  /// A launcher that says only what the test makes it say.
  private final class RawLauncher: Sendable {
    let manager: LauncherConnection
    private let socket: RecordSocket
    private let answers = AsyncStream.makeStream(of: RecordSocket.Record.self)
    private let ends = AsyncStream.makeStream(of: Void.self)
    private let far = FarEnds()

    init() throws {
      let (one, other) = try OwnedDescriptor.socketPair()
      manager = LauncherConnection(
        one, later: ManualTime().later,
        onRequest: { [far] request, reply in
          guard case .guest = request else { return reply(.done) }
          guard let (near, there) = try? OwnedDescriptor.socketPair() else { return }
          far.all.withLock { $0.append(there) }
          reply(.connection(near))
        }, onEnd: { [ends] in ends.continuation.finish() })
      socket = RecordSocket(
        other, onRecord: { [answers] _, record in answers.continuation.yield(record) },
        onEnd: { [answers] _ in answers.continuation.finish() })
      atTimeLimit { [manager, socket] in
        manager.close()
        socket.close()
      }
    }

    func ask(_ request: LinkRequest, id: UInt64) throws {
      try socket.send(LinkRecord.bytes(of: request, id: id))
    }
    func confirm(_ id: UInt64) throws { try socket.send(LinkRecord.received(id)) }
    func close() { socket.close() }

    /// The result, after closing any connection that came with it.
    func answer() async throws -> UInt8 {
      for await record in answers.stream {
        for descriptor in record.descriptors { descriptor.close() }
        return record.bytes[1]
      }
      throw EngineError.closed
    }
    func untilTheManagerEndsTheLink() async throws {
      for await _ in ends.stream {}
      try Task.checkCancellation()
    }

    /// Whether anybody still has the connection with this number, without waiting.
    func isHeld(_ number: Int) -> Bool {
      var byte: UInt8 = 0
      let end = far.all.withLock { $0[number] }
      return recv(end.descriptor, &byte, 1, Int32(MSG_DONTWAIT)) == -1 && errno == EAGAIN
    }
    /// Returns once nobody has it any more.
    func untilClosed(_ number: Int) async throws {
      let end = far.all.withLock { $0[number] }
      let count = try await onOwnThread(endedBy: end.descriptor) {
        var byte: UInt8 = 0
        return read(end.descriptor, &byte, 1)
      }
      #expect(count == 0)
    }
  }

  @Test func theManagerKeepsItsCopyUntilTheLauncherHasIt() async throws {
    let launcher = try RawLauncher()
    try launcher.ask(.guest, id: 7)
    #expect(try await launcher.answer() == 0)
    // The answers go out one by one, so by the second one the first is long done.
    try launcher.ask(.launch, id: 8)
    #expect(try await launcher.answer() == 0)
    #expect(launcher.isHeld(0))
    try launcher.confirm(7)
    try await launcher.untilClosed(0)
  }

  /// The real launcher's side.
  @Test func theLauncherSaysThatItHasTheConnection() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let far = Mutex<OwnedDescriptor?>(nil)
    let time = ManualTime()
    let manager = LauncherConnection(
      one, later: time.later,
      onRequest: { _, reply in
        guard let (near, there) = try? OwnedDescriptor.socketPair() else { return }
        far.withLock { $0 = there }
        reply(.connection(near))
      }, onEnd: {})
    let link = ManagerLink(other, later: time.later) { _ in }
    atTimeLimit { link.close() }
    let own = try await link.begin(ConnectionKind.guest).value()
    own.close()
    // Only the manager's copy is left, and nothing else is asked for.
    let end = try #require(far.withLock { $0 })
    let count = try await onOwnThread(endedBy: end.descriptor) {
      var byte: UInt8 = 0
      return read(end.descriptor, &byte, 1)
    }
    #expect(count == 0)
    withExtendedLifetime((manager, link)) {}
  }

  /// A launcher that never says so only runs out of requests of its own.
  @Test func connectionsCountUntilTheLauncherHasThem() async throws {
    let launcher = try RawLauncher()
    let limit = LauncherConnection.waitingLimit
    for id in 1...limit {
      try launcher.ask(.guest, id: UInt64(id))
      #expect(try await launcher.answer() == 0)
    }
    try launcher.ask(.launch, id: 1000)
    #expect(try await launcher.answer() == LinkRefusal.tooMany.rawValue)
    #expect((0..<limit).allSatisfy(launcher.isHeld))
    try launcher.confirm(1)
    try launcher.ask(.launch, id: 1001)
    #expect(try await launcher.answer() == 0)
    // The end of the link is the end of everything that it left open.
    launcher.close()
    for number in 0..<limit { try await launcher.untilClosed(number) }
  }

  @Test(arguments: ["unknown", "twice", "early"])
  func aConnectionThatNobodySentEndsTheLink(_ mistake: String) async throws {
    let launcher = try RawLauncher()
    try launcher.ask(.guest, id: 1)
    #expect(try await launcher.answer() == 0)
    switch mistake {
    case "unknown": try launcher.confirm(99)
    case "twice":
      try launcher.confirm(1)
      try launcher.confirm(1)
    default:
      // An answer without a connection has nothing to confirm.
      try launcher.ask(.launch, id: 2)
      #expect(try await launcher.answer() == 0)
      try launcher.confirm(2)
    }
    try await launcher.untilTheManagerEndsTheLink()
    try await launcher.untilClosed(0)
  }

  /// Numbers are the launcher's business. Each connection still needs its own word.
  @Test func aRepeatedNumberReleasesOneConnectionAtATime() async throws {
    let launcher = try RawLauncher()
    for _ in 0..<2 {
      try launcher.ask(.guest, id: 5)
      #expect(try await launcher.answer() == 0)
    }
    try launcher.confirm(5)
    try launcher.ask(.launch, id: 6)
    #expect(try await launcher.answer() == 0)
    #expect([0, 1].count { launcher.isHeld($0) } == 1)
    try launcher.confirm(5)
    try await launcher.untilClosed(0)
    try await launcher.untilClosed(1)
  }

  @Test func aLateWordAfterTheEndChangesNothing() async throws {
    let launcher = try RawLauncher()
    try launcher.ask(.guest, id: 1)
    #expect(try await launcher.answer() == 0)
    launcher.manager.close()
    try await launcher.untilTheManagerEndsTheLink()
    try await launcher.untilClosed(0)
    // The launcher may not have heard of the end yet.
    try? launcher.confirm(1)
    #expect(!launcher.isHeld(0))
  }

  /// What macOS really does. Only a Mac can fail this: with the manager's copy closed
  /// at once, about one connection in eleven arrived dead there. Linux keeps them.
  @Test func everyConnectionArrivesAliveWhileOthersClose() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let time = ManualTime()
    let manager = LauncherConnection(
      one, later: time.later,
      onRequest: { _, reply in
        guard let (near, there) = try? OwnedDescriptor.socketPair() else { return }
        // Waits in the connection, also after this end has closed.
        guard write(there.descriptor, "x", 1) == 1 else { return }
        there.close()
        reply(.connection(near))
      }, onEnd: {})
    let link = ManagerLink(other, later: time.later) { _ in }
    // Closing any local socket makes the kernel look for abandoned ones.
    let isOver = Mutex(false)
    defer { isOver.withLock { $0 = true } }
    let closers = (0..<4).map { _ in
      Task {
        try await onOwnThread {
          while !isOver.withLock({ $0 }) { _ = try? OwnedDescriptor.socketPair() }
        }
      }
    }
    atTimeLimit {
      isOver.withLock { $0 = true }
      link.close()
    }
    let dead = try await withThrowingTaskGroup(of: Int.self) { group in
      for _ in 0..<8 {
        group.addTask {
          var dead = 0
          for _ in 0..<500 {
            let own = try await link.begin(ConnectionKind.guest).value()
            var byte: UInt8 = 0
            // Never waits, because the other end has closed.
            if read(own.descriptor, &byte, 1) != 1 || byte != UInt8(ascii: "x") { dead += 1 }
          }
          return dead
        }
      }
      return try await group.reduce(0, +)
    }
    isOver.withLock { $0 = true }
    for closer in closers { try await closer.value }
    #expect(dead == 0, "Dead of 4,000 connections: \(dead)")
    withExtendedLifetime((manager, link)) {}
  }
}
