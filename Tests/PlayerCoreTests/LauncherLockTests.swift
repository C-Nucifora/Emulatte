#if os(macOS)
  import Darwin
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Launcher lock")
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
