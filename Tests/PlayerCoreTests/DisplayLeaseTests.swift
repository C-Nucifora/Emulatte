#if os(macOS)
  import Darwin
  import FileLocks
  import Foundation
  import Synchronization
  import Testing

  @testable import EngineClient
  @testable import PlayerCore

  @Suite("Display leases", .timeLimit(.minutes(1)))
  struct DisplayLeaseTests {
    @Test func disconnectClearsTheOwnerButKeepsThePortLockedUntilRelease() throws {
      try withDisplayLocks { locks in
        let occupied: Set<Int> = [1, 3]
        try withExtendedLifetime(try locks.lease(occupiedPorts: occupied)) { first in
          #expect(first.index == 2)
          #expect(locks.abandoned().isEmpty)
          first.markDisconnected()

          let next = try locks.lease(occupiedPorts: occupied)
          #expect(next.index == 4)
          next.markDisconnected()
        }
        #expect(locks.abandoned().isEmpty)
        #expect(try locks.lease(occupiedPorts: occupied).index == 2)
      }
    }

    @Test func notificationRoutingRequiresALiveLeaseForThisProcessAndSession() throws {
      try withDisplayLocks { locks in
        func owns(_ port: Int, _ session: UUID, _ pid: pid_t) -> Bool {
          DisplayLease.owns(port: port, session: session, pid: pid, support: locks.support)
        }
        let port = withExtendedLifetime(try locks.lease()) { lease in
          #expect(owns(lease.index, locks.session, getpid()))
          #expect(!owns(lease.index + 1, locks.session, getpid()))
          #expect(!owns(lease.index, UUID(), getpid()))
          #expect(!owns(lease.index, locks.session, getpid() / 10))
          return lease.index
        }
        // The file still identifies this process but the lock has gone.
        #expect(!owns(port, locks.session, getpid()))
        let next = try locks.lease()
        next.markDisconnected()
        #expect(!owns(next.index, locks.session, getpid()))
      }
    }

    @Test func fifteenLaunchersFillTheSecondaryDisplaysUntilOneCloses() throws {
      try withDisplayLocks { locks in
        var leases = try (1...15).map { _ in try locks.lease() }
        #expect(leases.map(\.index) == Array(1...15))
        #expect(throws: PlayerError.self) { try locks.lease() }

        leases.remove(at: 6).markDisconnected()
        try withExtendedLifetime(leases) {
          let replacement = try locks.lease()
          #expect(replacement.index == 7)
        }
      }
    }

    /// Fifteen windows close and fifteen open. The locks are free before Android has
    /// let go of the last display.
    @Test func aNewWindowWaitsForADisplayThatIsOnItsWayOut() async throws {
      try await withTemporaryFolder { support in
        let locks = DisplayLocks(support: support)
        let others = try (1...14).map { _ in try locks.lease() }
        var asked = 0
        let lease = try await DisplayLease.take(
          session: locks.session, support: support, clock: .noTime
        ) {
          asked += 1
          return asked == 1 ? Set(1...15) : Set(1...14)
        }
        #expect(lease.index == 15)
        #expect(asked == 2)
        // With a window on every display there is nothing to wait for.
        await #expect(throws: PlayerError.self) {
          _ = try await DisplayLease.take(
            session: locks.session, support: support, clock: .refusesToWait
          ) { Set(1...15) }
        }
        withExtendedLifetime((others, lease)) {}
      }
    }

    /// The manager has just taken the last lock to switch that display off.
    @Test func theManagersHoldDoesNotLookLikeAWindow() async throws {
      try await withTemporaryFolder { support in
        let locks = DisplayLocks(support: support)
        let others = try (1...14).map { _ in try locks.lease() }
        // A window had it before, and took its name off.
        try locks.lease().markDisconnected()
        var hold = DisplayLease.claim(15, session: locks.session, support: support)
        try #require(hold != nil)
        #expect(DisplayLease.hasWindow(14, session: locks.session, support: support))
        #expect(!DisplayLease.hasWindow(15, session: locks.session, support: support))
        var asked = 0
        let lease = try await DisplayLease.take(
          session: locks.session, support: support, clock: .noTime
        ) {
          asked += 1
          if asked == 2 { hold = nil }
          return asked == 1 ? Set(1...15) : Set(1...14)
        }
        #expect(lease.index == 15)
        #expect(hold == nil)
        withExtendedLifetime((others, lease)) {}
      }
    }

    /// Its launcher closed the connection because the engine was slow, and still runs.
    @Test func aDisplayIsNotClaimedWhileItsLauncherRuns() throws {
      try withDisplayLocks { locks in
        // This process holds no lock any more, but its name is still there.
        let index = try locks.lease().index
        #expect(DisplayLease.claim(index, session: locks.session, support: locks.support) == nil)
        // A name from an earlier Android says nothing about this one.
        let claimed = DisplayLease.claim(index, session: UUID(), support: locks.support)
        #expect(claimed?.index == index)
      }
    }

    @Test func oneAtATimeChangesADisplay() throws {
      try withDisplayLocks { locks in
        // There is no folder yet, and the first change makes it.
        #expect(!FileManager.default.fileExists(atPath: locks.support.path + "/Displays"))
        // One who waits hears the same holder for as long as nothing moves.
        func holder() -> String? {
          guard case .taken(let holder) = DisplayLease.turn(support: locks.support) else {
            return nil
          }
          return holder
        }
        var seen: [String?] = []
        for _ in 0..<2 {
          let turn = DisplayLease.turn(support: locks.support)
          guard case .turn = turn else { throw PlayerError("The turn is not free.") }
          seen += [holder(), holder()]
          withExtendedLifetime(turn) {}
        }
        #expect(seen[0]?.count == 36 && seen[0] == seen[1])
        #expect(seen[2]?.count == 36 && seen[2] == seen[3])
        #expect(seen[0] != seen[2])
      }
    }

    @Test func aTurnThatCannotExistIsNotWaitedFor() throws {
      try withDisplayLocks { locks in
        // A file is in the place of the folder.
        try Data().write(to: locks.support.appending(path: "Displays"))
        guard case .unavailable = DisplayLease.turn(support: locks.support) else {
          throw PlayerError("Somebody would wait for this.")
        }
      }
    }

    @Test func aDisplayWithAWindowCannotBeClaimed() throws {
      try withDisplayLocks { locks in
        let lease = try locks.lease()
        #expect(DisplayLease.claim(lease.index, session: locks.session, support: locks.support) == nil)
        withExtendedLifetime(lease) {}
        let free = try #require(
          DisplayLease.claim(2, session: locks.session, support: locks.support))
        // A launcher takes another one meanwhile.
        let other = try locks.lease(occupiedPorts: [1])
        #expect(other.index == 3)
        withExtendedLifetime((free, other)) {}
      }
    }

    @Test func recoveryHoldsTheLockAndCanRetryAnInterruptedDisconnect() throws {
      try withDisplayLocks { locks in
        // Drop the descriptor without marking the display disconnected, as on process exit.
        let index = try locks.lease().index
        // A shorter PID can match every byte up to the last digit of the owner's PID.
        #expect(locks.abandoned(pid: getpid() / 10).isEmpty)
        try withExtendedLifetime(locks.abandoned()) { pending in
          #expect(pending.map(\.index) == [index])
          #expect(locks.abandoned().isEmpty)
          let other = try locks.lease()
          #expect(other.index == 2)
          other.markDisconnected()
        }

        withExtendedLifetime(locks.abandoned()) { retry in
          #expect(retry.map(\.index) == [index])
          retry.first?.markDisconnected()
        }
        #expect(locks.abandoned().isEmpty)
        #expect(try locks.lease().index == index)
      }
    }

    @Test func recoveryOutlastsALookFromTheEngine() async throws {
      try await withTemporaryFolder { support in
        let locks = DisplayLocks(support: support)
        let index = try locks.lease().index
        // The engine takes a shared lock for a moment to see who has the window.
        let engine = LockFile.open(
          support.appending(path: "Displays/\(index).lock").path, O_RDONLY)
        try #require(engine >= 0)
        defer { close(engine) }
        try #require(flock(engine, LOCK_SH | LOCK_NB) == 0)
        let busy = await DisplayLease.abandoned(
          session: locks.session, pid: getpid(), support: support, patience: .zero)
        #expect(busy.isEmpty)

        let retried = Mutex(false)
        let recovered = await DisplayLease.abandoned(
          session: locks.session, pid: getpid(), support: support,
          clock: PanelClock(
            now: { .zero },
            pause: { _ in
              retried.withLock { $0 = true }
              _ = flock(engine, LOCK_UN)
            }))
        #expect(retried.withLock { $0 })
        #expect(recovered.map(\.index) == [index])
      }
    }

    @Test func aLateExitFromTheOldSessionCannotReclaimAReusedPort() throws {
      try withDisplayLocks { old in
        let occupied = Set(1..<15)
        let index = try old.lease(occupiedPorts: occupied).index
        #expect(index == 15)
        let current = DisplayLocks(support: old.support)
        let replacement = try current.lease(occupiedPorts: occupied).index
        #expect(replacement == index)
        #expect(old.abandoned().isEmpty)
        #expect(current.abandoned().map(\.index) == [replacement])
      }
    }

    @Test func withdrawingAnOldRecordPreservesTheNewSession() throws {
      try withDisplayLocks { locks in
        let url = locks.support.appending(path: "Session.json")
        let stale = SessionRecord(runtime: locks.support)
        let current = SessionRecord(runtime: locks.support)
        try JSONEncoder().encode(current).write(to: url)

        stale.withdraw(at: url)
        #expect(SessionRecord.current(at: url)?.id == current.id)
        current.withdraw(at: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
      }
    }
  }

  extension PanelClock {
    /// Pauses end at once and no time passes, so only what a test changes ends a wait.
    fileprivate static let noTime = PanelClock(now: { .zero }, pause: { _ in })
    fileprivate static let refusesToWait = PanelClock(
      now: { .zero }, pause: { _ in throw CancellationError() })
  }

  /// Real locks in a folder of their own.
  ///
  /// All of them belong to this one process. So this can't show that macOS frees a lock
  /// when its launcher dies, nor two launchers that start at the same moment.
  private struct DisplayLocks {
    let support: URL
    let session = UUID()

    func lease(occupiedPorts: Set<Int> = []) throws -> DisplayLease {
      try DisplayLease(session: session, occupiedPorts: occupiedPorts, support: support)
    }

    /// Tries each display once.
    func abandoned(pid: pid_t = getpid()) -> [DisplayLease] {
      (1..<16).compactMap {
        let found = DisplayLease.reclaim($0, session: session, pid: pid, support: support)
        if case .reclaimed(let lease) = found { return lease } else { return nil }
      }
    }
  }

  private func withDisplayLocks(_ test: (DisplayLocks) throws -> Void) throws {
    let files = FileManager.default
    let support = files.temporaryDirectory.appending(
      path: "Emulatte-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(
      at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
      do { try files.removeItem(at: support) } catch { Issue.record(error) }
    }
    try test(DisplayLocks(support: support))
  }
#endif
