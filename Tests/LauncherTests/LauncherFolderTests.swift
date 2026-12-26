#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import Darwin
  import Foundation
  import Synchronization
  import Testing

  @testable import AppLaunchers

  extension LauncherFiles {
    /// The tests need a call to be waiting for the folder's lock, and nothing
    /// tells when it is. If a busy Mac starts the call too late, they pass
    /// without having tried it.
    @Suite("Launcher folders")
    struct LauncherFolderTests {
      /// Runs `call` on its own thread and `change` once it waits for the lock.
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
        usleep(300_000)
        let changed = Result { try change() }
        flock(folder, LOCK_UN)
        done.wait()
        try changed.get()
        // Stop here if it isn't free, or the next call would wait for it forever.
        try #require(flock(folder, LOCK_EX | LOCK_NB) == 0, "The call still has the lock.")
        return failure.withLock { $0 }
      }

      @Test func anErrorAfterTheWaitGivesTheLockBack() throws {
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

      @Test func aRepairKeepsWhatWasWrittenWhileItWaited() throws {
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
