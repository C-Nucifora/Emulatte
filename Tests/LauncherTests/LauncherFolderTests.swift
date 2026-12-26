#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import Darwin
  import Foundation
  import Synchronization
  import Testing

  @testable import AppLaunchers

  extension LauncherFiles {
    @Suite("Launcher folders")
    struct LauncherFolderTests {
      /// A second open of this test's private folder shows that the caller
      /// reached the lock path. It cannot tell us whether flock has begun.
      private func openedAgain(_ folder: Int32) throws -> Bool {
        var original = stat()
        try #require(fstat(folder, &original) == 0)
        var other = stat()
        for fd in 0..<getdtablesize() where fd != folder {
          if fstat(fd, &other) == 0, other.st_dev == original.st_dev,
            other.st_ino == original.st_ino { return true }
        }
        return false
      }

      private func whileWaiting(
        for launcher: URL, _ call: @escaping @Sendable () throws -> Void, change: () throws -> Void
      ) throws -> (any Error)? {
        let folder = open(
          launcher.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(folder >= 0)
        defer { close(folder) }
        try #require(flock(folder, LOCK_EX | LOCK_NB) == 0)
        let failure = Mutex<(any Error)?>(nil)
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
          do { try call() } catch { failure.withLock { $0 = error } }
          done.signal()
        }
        let deadline = DispatchTime.now() + .seconds(45)
        while try !openedAgain(folder) {
          try #require(done.wait(timeout: .now() + .milliseconds(1)) == .timedOut, // test-wait-ok Its own thread signals, and the deadline ends the poll.
            "The call ended before the folder was unlocked.")
          try #require(DispatchTime.now() < deadline, "The call never opened the folder.")
        }
        // Give the call time to get from that open into flock, so that code which
        // looks before it locks sees the folder as it was. This fixes no timing
        // problem. It can only make the test stronger. Under load the test falls
        // back to proving that the call arrived, and it never fails a correct build.
        usleep(300_000)
        let changed = Result { try change() }
        flock(folder, LOCK_UN)
        try #require(done.wait(timeout: deadline) == .success, "The call did not finish.") // test-wait-ok Its own thread signals, and the deadline ends this.
        try changed.get()
        // Stop here if it isn't free, or the next call would wait for it forever.
        try #require(flock(folder, LOCK_EX | LOCK_NB) == 0, "The call still has the lock.")
        return failure.withLock { $0 }
      }

      @Test func anErrorLeavesTheFolderUnlocked() throws {
        try withFolder { root in
          let launchers = root.appending(path: "Launchers")
          let app = try make(in: launchers).url
          defer { chmod(launchers.path, 0o700) }
          let failure = try whileWaiting(for: app) {
            try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: launchers)
          } change: {
            // Nothing in this folder can be looked at any more.
            try #require(chmod(launchers.path, 0) == 0)
          }
          #expect(failure != nil)
          chmod(launchers.path, 0o700)
          try #expect(!make(in: launchers).changed)
        }
      }

      @Test func aSupersededLaunchCannotReplaceTheNewerLauncher() throws {
        try withFolder { root in
          let launchers = root.appending(path: "Launchers")
          let latest = notes(label: "Notebook", versionName: "9", versionCode: 90)
          let app = try make(in: launchers, latest).url
          let program = try TestProgram.genuine.get()
          let current = Mutex(true)
          let failure = try whileWaiting(for: app) {
            _ = try AppLauncher.make(
              in: launchers, executable: program, app: notes(), icns: nil,
              isCurrent: { current.withLock { $0 } })
          } change: {
            current.withLock { $0 = false }
          }
          #expect(failure is CancellationError)
          try #expect(!make(in: launchers, latest).changed)
        }
      }

      @Test func aCancelledRemovalLeavesTheNewOwnersLauncherInPlace() throws {
        try withFolder { root in
          let launchers = root.appending(path: "Launchers")
          let app = try make(in: launchers).url
          let current = Mutex(true)
          let failure = try whileWaiting(for: app) {
            try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: launchers,
              isCurrent: { current.withLock { $0 } })
          } change: {
            current.withLock { $0 = false }
          }
          #expect(failure is CancellationError)
          try #expect(!make(in: launchers).changed)
        }
      }

      @Test func aRepairKeepsWhatWasWrittenBeforeItsLock() throws {
        try withFolder { root in
          let launchers = root.appending(path: "Launchers")
          let app = try make(in: launchers).url
          let newer = try make(
            in: root.appending(path: "Newer"), notes(versionName: "9", versionCode: 90)
          ).url
          let program = try TestProgram.genuine.get()
          let failure = try whileWaiting(for: app) {
            _ = try AppLauncher.repair(app, in: launchers, executable: program)
          } change: {
            let paths = [newer, app].map { $0.appending(path: "Contents").path }
            try #require(renamex_np(paths[0], paths[1], UInt32(RENAME_SWAP)) == 0)
          }
          #expect(failure == nil)
          try #expect(propertyList(app)["CFBundleVersion"] as? String == "90")
        }
      }
    }
  }
#endif
