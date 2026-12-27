#if os(macOS)
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Runtime folders", .timeLimit(.minutes(1)))
  struct RuntimeFolderTests {
    private func folder(_ name: String, in root: URL) throws -> URL {
      let folder = root.appending(component: name, directoryHint: .isDirectory)
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      return folder
    }

    @Test func onlyDeadRuntimesGo() async throws {
      try await withTemporaryFolder { root in
        let data = PlayerData(home: root, temporary: root)
        let dead = try folder("ap.dead01", in: root)
        // The manager was killed, so nobody has the lock any more.
        do { _ = try RuntimeMark(in: dead) }
        try Data().write(to: dead.appending(component: "a file of the engine"))

        let live = try folder("ap.live01", in: root)
        let mark = try RuntimeMark(in: live)
        let served = try folder("ap.serv01", in: root)
        do { _ = try RuntimeMark(in: served) }
        let engine = try GuestListener(path: served.appending(component: "vsock.sock").path)
        let unmarked = try folder("ap.other1", in: root)
        let named = try folder("ap.toolong", in: root)
        do { _ = try RuntimeMark(in: named) }
        let link = root.appending(component: "ap.link01")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: named)

        data.removeDeadRuntimes()
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(
          Set(left)
            == Set([live, served, unmarked, named, link].map(\.lastPathComponent)))
        withExtendedLifetime((mark, engine)) {}
      }
    }

    @Test func aFolderHasOneOwner() async throws {
      try await withTemporaryFolder { root in
        let runtime = try folder("ap.live01", in: root)
        let mark = try RuntimeMark(in: runtime)
        #expect(throws: POSIXError.self) { _ = try RuntimeMark(in: runtime) }
        withExtendedLifetime(mark) {}
      }
    }
  }
#endif
