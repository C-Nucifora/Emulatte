import Darwin
import Foundation
import FrameMemory
import FrameMemoryTestSupport
import IOSurface
import Synchronization
import Testing

@Suite("Surface broker", .timeLimit(.minutes(1)))
struct SurfaceBrokerTests {
  private let session = UUID().uuidString
  private let slots =
    (0..<3).map { _ in
      IOSurface(properties: [
        .width: 64, .height: 64, .bytesPerElement: 4, .bytesPerRow: 256,
        .pixelFormat: 0x4247_5241,
      ])!
    } as CFArray

  /// This process, as the other end of its own control connection sees it.
  private func ownToken() throws -> audit_token_t {
    var sockets: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { for fd in sockets { close(fd) } }
    var token = audit_token_t()
    try #require(player_broker_peer(sockets[0], &token))
    #expect(pid_t(bitPattern: token.val.5) == getpid())
    return token
  }

  /// A later process with the same ID differs only in the last word.
  private func successor(of token: audit_token_t) -> audit_token_t {
    var other = token
    other.val.7 &+= 1
    return other
  }

  /// Runs `body` with a support folder where this process holds the window's lease.
  private func withLease<Result>(
    window: UInt64 = 7, _ body: (_ support: String, _ lock: Int32) throws -> Result
  ) throws -> Result {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
    try files.createDirectory(
      at: folder.appending(path: "Displays"), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: folder) }
    let owner = Array("\(session):\(getpid())".utf8)
    let path = folder.appending(path: "Displays/\(window).lock").path
    let lock = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    try #require(lock >= 0)
    defer { close(lock) }
    try #require(write(lock, owner, owner.count) == owner.count)
    try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
    return try body(folder.path, lock)
  }

  private struct Handoff {
    var sent: Bool
    var received: Bool
  }

  /// Runs `client` on another thread while the producer waits on the port.
  private func handoff(
    support: String, window: UInt64 = 7, session: String? = nil, peer: audit_token_t,
    timeout: UInt32 = 5000, client: @escaping @Sendable (mach_port_t) -> Bool
  ) throws -> Handoff {
    let port = player_broker_open(nil)
    try #require(port != 0)
    defer { player_broker_close(port) }
    let received = Mutex(false)
    let finished = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      let result = client(port)
      received.withLock { $0 = result }
      finished.signal()
    }
    let sent = player_broker_send(
      port, peer, session ?? self.session, support, window, slots, timeout)
    try #require(finished.wait(timeout: .now() + 45) == .success, "The client did not return.")
    return Handoff(sent: sent, received: received.withLock { $0 })
  }

  @Test(arguments: [0, 7] as [UInt64])
  func requiresALiveLeaseForThisSession(window: UInt64) throws {
    let token = try ownToken()
    try withLease(window: window) { support, lock in
      func attempt(session: String? = nil, window asked: UInt64) throws -> Handoff {
        try handoff(support: support, window: asked, session: session, peer: token) {
          player_broker_request($0, token, 5000) != nil
        }
      }
      let valid = try attempt(window: window)
      #expect(valid.sent && valid.received)
      for refused in [
        try attempt(session: UUID().uuidString, window: window),
        try attempt(session: session.lowercased(), window: window),
        try attempt(window: window + 1),
      ] {
        #expect(!refused.sent && !refused.received)
      }
      try #require(flock(lock, LOCK_UN) == 0)
      let unlocked = try attempt(window: window)
      #expect(!unlocked.sent && !unlocked.received)
    }
  }

  /// Every way of getting the request wrong that a process of this user could try.
  private static func sendHostileMessages(to port: mach_port_t) -> Bool {
    let inbox = player_broker_open(nil)
    guard inbox != 0 else { return false }
    defer { player_broker_close(inbox) }
    let request: Int32 = 0x415601
    let messages: [(id: Int32, size: UInt32, reply: Bool, descriptor: Bool)] = [
      (0, 24, true, false),  // another ID
      (request + 1, 64, true, true),  // looks like a reply
      (request, 28, true, false),  // one word too long
      (request, 1024, true, true),  // larger than the receive buffer
      (request, 40, true, true),  // carries a right nobody asked for
      (request, 24, false, false),  // nowhere to reply
    ]
    return messages.allSatisfy {
      player_send_test_message(port, inbox, $0.id, $0.size, $0.reply, $0.descriptor)
        == KERN_SUCCESS
    }
  }

  @Test func ignoresMalformedMessagesUntilTheRealRequest() throws {
    let token = try ownToken()
    try withLease { support, _ in
      let result = try handoff(support: support, peer: token) { port in
        Self.sendHostileMessages(to: port) && player_broker_request(port, token, 5000) != nil
      }
      #expect(result.sent)
      #expect(result.received)
    }
  }

  @Test func ignoresARequestFromAnotherProcessUntilTheDeadline() throws {
    let token = try ownToken()
    try withLease { support, _ in
      let start = ContinuousClock.now
      let result = try handoff(support: support, peer: successor(of: token), timeout: 300) {
        player_broker_request($0, token, 5000) != nil
      }
      #expect(!result.sent && !result.received)
      // It kept waiting for the real peer after refusing this one.
      #expect(ContinuousClock.now - start >= .milliseconds(290))
    }
  }

  @Test func refusesSurfacesFromAProcessThatIsNotTheControlPeer() throws {
    let token = try ownToken()
    let other = successor(of: token)
    try withLease { support, _ in
      let result = try handoff(support: support, peer: token) {
        player_broker_request($0, other, 5000) != nil
      }
      #expect(result.sent)
      #expect(!result.received)
    }
  }

  @Test func peerTokenNeedsAConnectedSocket() throws {
    var token = audit_token_t()
    #expect(!player_broker_peer(-1, &token))
    let lonely = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(lonely >= 0)
    defer { close(lonely) }
    #expect(!player_broker_peer(lonely, &token))
  }

  @Test func refusesNamesThatBootstrapWouldCutShort() throws {
    let name = String(repeating: "n", count: 128)
    #expect(player_broker_open(name) == 0)
    #expect(player_broker_receive(name, try ownToken(), 100) == nil)
  }

  @Test func everyPathReleasesItsPortRights() throws {
    let token = try ownToken()
    let stranger = successor(of: token)
    let rounds = 300
    try withLease { support, _ in
      func round() throws {
        // Dropped messages, then a complete handoff.
        let valid = try handoff(support: support, peer: token) { port in
          Self.sendHostileMessages(to: port) && player_broker_request(port, token, 5000) != nil
        }
        #expect(valid.sent && valid.received)
        // A peer without a lease, and a reply the consumer refuses.
        _ = try handoff(support: support, window: 8, peer: token) {
          player_broker_request($0, token, 5000) != nil
        }
        _ = try handoff(support: support, peer: token) {
          player_broker_request($0, stranger, 5000) != nil
        }
        // A request that times out because the queue is full.
        let port = player_broker_open(nil)
        defer { player_broker_close(port) }
        for _ in 0..<5 {
          #expect(player_send_test_message(port, 0, 1, 24, false, false) == KERN_SUCCESS)
        }
        #expect(player_broker_request(port, token, 1) == nil)
      }
      try round()
      let before = player_count_port_references()
      try #require(before > 0)
      for _ in 0..<rounds { try autoreleasepool { try round() } }
      let after = player_count_port_references()
      // Other suites run in this process at the same time and hold a few dozen
      // ports. Leaking a single right per round would add three hundred.
      #expect(after < before + UInt64(rounds / 2), "\(before) references became \(after)")
    }
  }
}
