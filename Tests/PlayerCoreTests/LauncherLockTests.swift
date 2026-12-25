#if os(macOS)
  import Darwin
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Launcher lock", .timeLimit(.minutes(1)))
  struct LauncherLockTests {
    @Test func onlyOneCopyLooksAfterTheLaunchers() async throws {
      try await withTemporaryFolder { support in
        var first = LauncherLock(support: support)
        #expect(first != nil)
        #expect(LauncherLock(support: support) == nil)
        first = nil
        _ = try afterRelease { try #require(LauncherLock(support: support)) }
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

    @Test func seesAnotherCopyManagingAndroid() async throws {
      try await withTemporaryFolder { support in
        #expect(!SessionLock.isTaken(support: support))
        let path = support.appending(path: "Manager.lock").path
        let manager = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(manager >= 0)
        #expect(!SessionLock.isTaken(support: support))
        try #require(flock(manager, LOCK_EX | LOCK_NB) == 0)
        #expect(SessionLock.isTaken(support: support))
        close(manager)
        try afterRelease {
          if SessionLock.isTaken(support: support) { throw PlayerError("Still locked.") }
        }
      }
    }
  }
#endif
