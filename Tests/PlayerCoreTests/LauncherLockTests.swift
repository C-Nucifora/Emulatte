#if os(macOS)
  import Darwin
  import FileLocks
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Launcher lock", .timeLimit(.minutes(1)))
  struct LauncherLockTests {
    @Test func theLockIsFreeOnceTheCopyThatHadItIsGone() async throws {
      try await withTemporaryFolder { support in
        for _ in 0..<3 {
          guard case .mine(let lock) = LauncherLock.claim(support: support) else {
            Issue.record("The previous claim still holds the lock.")
            return
          }
          withExtendedLifetime(lock) {
            guard case .taken = LauncherLock.claim(support: support) else {
              Issue.record("Two copies claimed the lock.")
              return
            }
          }
        }
      }
    }

    /// Copies that open and quit at the same moment. One that lost must never
    /// take the changeover for a problem with the folder, because it would then
    /// open without the lock and answer launchers as well.
    @Test func aCopyThatLosesTheRaceAlwaysKnowsIt() async throws {
      try await withTemporaryFolder { support in
        let unsure = await withTaskGroup(of: Int.self) { group in
          for _ in 0..<8 {
            group.addTask {
              var unsure = 0
              for _ in 0..<4000 {
                if case .unavailable = LauncherLock.claim(support: support) { unsure += 1 }
              }
              return unsure
            }
          }
          return await group.reduce(0, +)
        }
        #expect(unsure == 0)
      }
    }

    @Test func onlyOneCopyOpensAndABadFolderIsNotAnotherCopy() async throws {
      try await withTemporaryFolder { support in
        guard case .mine(let lock) = LauncherLock.claim(support: support) else {
          Issue.record("The first copy did not get the lock.")
          return
        }
        withExtendedLifetime(lock) {
          guard case .taken = LauncherLock.claim(support: support) else {
            Issue.record("A second copy would open.")
            return
          }
        }
        // Another account can read this folder, so nothing may be kept in it.
        let shared = support.appending(path: "shared")
        try FileManager.default.createDirectory(
          at: shared, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        guard case .unavailable = LauncherLock.claim(support: shared) else {
          Issue.record("A folder problem looked like another copy.")
          return
        }
      }
    }

    @Test func aFailedLockQueryDoesNotReportAFreeFile() {
      #expect(LockFile.exclusiveLockStatus(-1) == nil)
    }

    @Test func seesAnotherCopyManagingAndroid() async throws {
      try await withTemporaryFolder { support in
        #expect(!SessionLock.isTaken(support: support))
        let path = support.appending(path: "Manager.lock").path
        let manager = LockFile.open(path, O_CREAT | O_RDWR, 0o600)
        try #require(manager >= 0)
        #expect(!SessionLock.isTaken(support: support))
        try #require(flock(manager, LOCK_EX | LOCK_NB) == 0)
        #expect(SessionLock.isTaken(support: support))
        close(manager)
        #expect(!SessionLock.isTaken(support: support))
      }
    }
  }
#endif
