#if os(macOS)
  import Darwin
  import FileLocks
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("System display lease")
  struct SystemDisplayLeaseTests {
    /// The surface broker in FrameMemory reads exactly this file.
    @Test func managerHoldsDisplayZeroInTheRecordTheBrokerReads() throws {
      let files = FileManager.default
      let support = files.temporaryDirectory.appending(path: "Emulatte-\(UUID().uuidString)")
      try files.createDirectory(
        at: support, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? files.removeItem(at: support) }
      let session = UUID()
      let path = support.appending(path: "Displays/0.lock").path

      try withExtendedLifetime(
        try #require(DisplayLease.system(session: session, support: support))
      ) { lease in
        #expect(lease.index == 0)
        #expect(
          try String(contentsOfFile: path, encoding: .utf8) == "\(session.uuidString):\(getpid())")
        let mode = try files.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(isLocked(path))

        // Launchers never take display 0, and the manager never unplugs it.
        #expect(DisplayLease.system(session: UUID(), support: support) == nil)
        let window = try DisplayLease(session: session, occupiedPorts: [], support: support)
        #expect(window.index == 1)
        window.markDisconnected()
      }
      #expect(!isLocked(path))
      let abandoned = (0..<16).filter {
        let found = DisplayLease.reclaim($0, session: session, pid: getpid(), support: support)
        if case .notAbandoned = found { return false } else { return true }
      }
      #expect(abandoned == [])
      #expect(DisplayLease.system(session: UUID(), support: support)?.index == 0)
    }

    private func isLocked(_ path: String) -> Bool {
      let descriptor = LockFile.open(path, O_RDONLY)
      defer { close(descriptor) }
      return LockFile.isLocked(descriptor)
    }
  }
#endif
