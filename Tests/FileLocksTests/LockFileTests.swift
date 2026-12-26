import Darwin
import FileLocks
import FileLocksTestSupport
import Foundation
import Testing

@Suite("Lock files", .timeLimit(.minutes(1)))
struct LockFileTests {
  private func withFolder(_ test: (String) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    try test(folder.path)
  }

  @Test func aNewProcessNeverGetsTheDescriptor() throws {
    try withFolder { folder in
      let ordinary = open(folder + "/ordinary", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
      let file = LockFile.open(folder + "/lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
      let directory = LockFile.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      defer { for descriptor in [ordinary, file, directory] { close(descriptor) } }
      try #require(min(ordinary, file, directory) >= 0)
      // O_CLOEXEC alone leaves the copy, which shows that this test can fail.
      #expect(player_child_receives(ordinary) == 1)
      #expect(player_child_receives(file) == 0)
      #expect(player_child_receives(directory) == 0)
      #expect(fcntl(file, F_GETFD) & FD_CLOEXEC != 0)
    }
  }

  @Test func aReleasedLockIsFreeWhileOtherProgramsStart() throws {
    try withFolder { folder in
      let path = folder + "/lock"
      let starting = DispatchGroup()
      for _ in 0..<4 {
        starting.enter()
        Thread.detachNewThread {
          defer { starting.leave() }
          for _ in 0..<50 {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/true")
            if (try? process.run()) != nil { process.waitUntilExit() }
          }
        }
      }
      var taken = 0
      var refused = 0
      while starting.wait(timeout: .now()) == .timedOut {
        let descriptor = LockFile.open(path, O_CREAT | O_RDWR, 0o600)
        try #require(descriptor >= 0)
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { taken += 1 } else { refused += 1 }
        // Like a process that ends: no unlock, only the last close.
        close(descriptor)
      }
      #expect(refused == 0, "Refused \(refused) times, taken \(taken) times")
      #expect(taken > 100)
    }
  }

  @Test func askingTellsAnExclusiveLockAndTakesNothing() throws {
    try withFolder { folder in
      let holder = LockFile.open(folder + "/lock", O_CREAT | O_RDWR, 0o600)
      let asker = LockFile.open(folder + "/lock", O_RDONLY)
      defer { for descriptor in [holder, asker] { close(descriptor) } }
      try #require(min(holder, asker) >= 0)
      #expect(!LockFile.isLocked(asker))
      #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
      #expect(LockFile.isLocked(asker))
      #expect(flock(holder, LOCK_SH | LOCK_NB) == 0)
      #expect(!LockFile.isLocked(asker))
      #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
    }
  }
}
