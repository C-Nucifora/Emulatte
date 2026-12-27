#if os(macOS)
  import Darwin
  import EngineClient
  import Foundation
  import FrameMemoryTestSupport
  import Synchronization
  import Testing

  @testable import PlayerCore

  @Suite("Connection service", .timeLimit(.minutes(1)))
  struct ConnectionServiceTests {
    private func connect(
      _ name: String, within limit: Duration = .seconds(30),
      isManager: @escaping @Sendable (audit_token_t) -> Bool = { _ in true }
    ) async throws -> OwnedDescriptor {
      try await onOwnThread {
        try ConnectionService.connect(to: name, within: limit, isManager: isManager)
      }
    }

    @Test func theLinkConnectsBothSides() async throws {
      let own = Mutex<OwnedDescriptor?>(nil)
      let service = try ConnectionService { request in
        #expect(request.peer.process == getpid())
        guard let (one, other) = try? OwnedDescriptor.socketPair() else { return }
        own.withLock { $0 = one }
        #expect(request.accept(other))
        #expect(!request.accept(other))
      }
      let link = try await connect(service.name) { $0.process == getpid() }
      let end = try #require(own.withLock { $0 })
      #expect(write(end.descriptor, "x", 1) == 1)
      var byte: UInt8 = 0
      #expect(read(link.descriptor, &byte, 1) == 1)
      #expect(byte == UInt8(ascii: "x"))
      #expect(fcntl(link.descriptor, F_GETFD) & FD_CLOEXEC != 0)
      own.withLock { $0 = nil }
    }

    @Test func theKindOfRequestArrives() async throws {
      let kinds = Mutex<[ConnectionService.Kind]>([])
      let service = try ConnectionService { request in kinds.withLock { $0.append(request.kind) } }
      for kind in [ConnectionService.Kind.report, .link] {
        await #expect(throws: EngineError.disconnected) {
          try await onOwnThread {
            _ = try ConnectionService.connect(
              to: service.name, for: kind, within: .seconds(30)) { _ in true }
          }
        }
      }
      #expect(kinds.withLock { $0 } == [.report, .link])
    }

    @Test func aRefusalEndsTheWait() async throws {
      let service = try ConnectionService { _ in }
      await #expect(throws: EngineError.disconnected) { _ = try await connect(service.name) }
    }

    /// Whoever is refused hears nothing, so the log has to say why.
    @Test(arguments: [LinkFault.notOurs, nil])
    func aRefusalHasAReason(_ reason: LinkFault?) async throws {
      let faults = Mutex<[LinkFault]>([])
      let service = try ConnectionService(
        onRefusal: { fault in faults.withLock { $0.append(fault) } },
        onRequest: { request in if let reason { request.refuse(reason) } })
      await #expect(throws: EngineError.disconnected) { _ = try await connect(service.name) }
      #expect(faults.withLock { $0 } == [reason ?? .unexplained])
    }

    /// For a failure that the log has already.
    @Test func aRefusalCanBeSilent() async throws {
      let faults = Mutex(0)
      let service = try ConnectionService(
        onRefusal: { _ in faults.withLock { $0 += 1 } }, onRequest: { $0.refuse(nil) })
      await #expect(throws: EngineError.disconnected) { _ = try await connect(service.name) }
      #expect(faults.withLock { $0 } == 0)
    }

    @Test func anAnswerIsNoRefusal() async throws {
      let faults = Mutex(0)
      let service = try ConnectionService(
        onRefusal: { _ in faults.withLock { $0 += 1 } },
        onRequest: { request in
          if let (_, other) = try? OwnedDescriptor.socketPair() { _ = request.accept(other) }
          request.refuse(.failed)
        })
      _ = try await connect(service.name)
      #expect(faults.withLock { $0 } == 0)
    }

    @Test func aLateRefusalEndsTheWait() async throws {
      let held = Mutex<ConnectionService.Request?>(nil)
      let service = try ConnectionService { request in held.withLock { $0 = request } }
      let waiting = Task { try await connect(service.name) }
      while held.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(1)) }
      held.withLock { $0 = nil }
      await #expect(throws: EngineError.disconnected) { _ = try await waiting.value }
    }

    @Test func aManagerThatStallsEndsTheWait() async throws {
      // Holds the first request and refuses the next.
      let held = Mutex<ConnectionService.Request?>(nil)
      let service = try ConnectionService { request in
        held.withLock { if $0 == nil { $0 = request } }
      }
      await #expect(throws: TransferError.timedOut) {
        _ = try await connect(service.name, within: .milliseconds(100))
      }
      // The service still answers whoever asks next.
      await #expect(throws: EngineError.disconnected) { _ = try await connect(service.name) }
      #expect(held.withLock { $0 != nil })
    }

    @Test func aStrangerCannotStandInForTheManager() async throws {
      let service = try ConnectionService { request in
        if let (_, other) = try? OwnedDescriptor.socketPair() { _ = request.accept(other) }
      }
      await #expect(throws: EngineError.untrustedPeer) {
        _ = try await connect(service.name) { _ in false }
      }
    }

    @Test func aNameThatNobodyHasFailsAtOnce() async {
      await #expect(throws: EngineError.disconnected) {
        _ = try await connect("org.local.emulatte.connections.nobody")
      }
    }

    /// Other programs can send anything to the port.
    @Test func malformedRequestsAreDropped() async throws {
      let asked = Mutex(0)
      let service = try ConnectionService { request in
        asked.withLock { $0 += 1 }
        if let (_, other) = try? OwnedDescriptor.socketPair() { _ = request.accept(other) }
      }
      var inbox = mach_port_t()
      try #require(
        mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &inbox) == KERN_SUCCESS)
      defer { mach_port_mod_refs(mach_task_self_, inbox, MACH_PORT_RIGHT_RECEIVE, -1) }
      let id: Int32 = 0x415701
      for (id, size, reply) in [
        (id, UInt32(32), true),  // Version 0
        (id, 24, true), (id, 36, true), (id, 1024, true), (id, 32, false), (id + 1, 32, true),
      ] {
        // The port holds five. The next one waits until the service has read some, and
        // the helper gives up after 5 seconds.
        let sent = try await onOwnThread { [inbox] in
          player_send_test_message(service.port, inbox, id, size, reply, false)
        }
        #expect(sent == KERN_SUCCESS)
      }
      // The queue is in order, so this answer comes after all of them.
      _ = try await connect(service.name)
      #expect(asked.withLock { $0 } == 1)
    }
  }
#endif
