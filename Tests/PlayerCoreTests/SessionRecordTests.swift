#if os(macOS)
  import Darwin
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Session record")
  struct SessionRecordTests {
    @Test func aPublishedRecordIsPrivateAndTrusted() throws {
      try withSession { session in
        #expect(try mode(session.file) == 0o600)
        #expect(SessionRecord.trusted(at: session.file)?.id == session.record.id)
        // Publishing again replaces the file and leaves nothing else behind.
        try session.record.publish(at: session.file)
        let names = try FileManager.default.contentsOfDirectory(atPath: session.support.path)
        #expect(names == ["Session.json"])
      }
    }

    @Test(arguments: ["[", #"{"a":"#])
    func deepJSON(_ opening: String) throws {
      try withSession { session in
        try Data(String(repeating: opening, count: 513).utf8).write(to: session.file)
        #expect(SessionRecord.trusted(at: session.file) == nil)
        #expect(SessionRecord.current(at: session.file) == nil)
      }
    }

    @Test func aLargeSessionCannotSupplySocketsOrGrants() throws {
      try withSession { session in
        var data = try Data(contentsOf: session.file)
        data.append(Data(repeating: 32, count: (64 << 10) - data.count))
        try data.write(to: session.file)
        #expect(SessionRecord.trusted(at: session.file)?.id == session.record.id)
        data.append(32)
        try data.write(to: session.file)
        #expect(SessionRecord.trusted(at: session.file) == nil)
        #expect(SessionRecord.current(at: session.file) == nil)
        session.record.withdraw(at: session.file)
        #expect(try Data(contentsOf: session.file) == data)
        try session.record.publish(at: session.file)
        #expect(SessionRecord.trusted(at: session.file)?.id == session.record.id)
      }
    }

    @Test func grantsBelongOnlyToTheCurrentManagerConnection() throws {
      try withSession { session in
        let first = UUID()
        let second = UUID()
        func grant() -> UUID? { SessionRecord.trusted(at: session.file)?.accessibilityGrant }
        #expect(grant() == nil)
        try session.record.publishAccessibilityGrant(first, at: session.file)
        #expect(grant() == first)
        #expect(try mode(session.file) == 0o600)
        try session.record.publishAccessibilityGrant(nil, at: session.file)
        #expect(grant() == nil)
        session.record.withdraw(at: session.file)
        #expect(throws: PlayerError.self) {
          try session.record.publishAccessibilityGrant(first, at: session.file)
        }
        let replacement = SessionRecord(runtime: session.runtime)
        try replacement.publish(at: session.file)
        try replacement.publishAccessibilityGrant(second, at: session.file)
        #expect(throws: PlayerError.self) {
          try session.record.publishAccessibilityGrant(nil, at: session.file)
        }
        #expect(grant() == second)
      }
    }

    enum Problem: CaseIterable {
      case openSupport, openFile, linkedFile, openRuntime, linkedRuntime
      case missingControl, missingGuest, fileInsteadOfSocket
    }

    @Test(arguments: Problem.allCases)
    func looseOrReplacedFilesAreNotTrusted(problem: Problem) throws {
      try withSession { session in
        let files = FileManager.default
        let control = session.runtime.appending(path: "control.sock")
        func move(_ url: URL) throws {
          let moved = url.deletingLastPathComponent().appending(path: "moved")
          try files.moveItem(at: url, to: moved)
          try files.createSymbolicLink(at: url, withDestinationURL: moved)
        }
        switch problem {
        case .openSupport: chmod(session.support.path, 0o755)
        case .openFile: chmod(session.file.path, 0o644)
        case .linkedFile: try move(session.file)
        case .openRuntime: chmod(session.runtime.path, 0o750)
        case .linkedRuntime: try move(session.runtime)
        case .missingControl: try files.removeItem(at: control)
        case .missingGuest: try files.removeItem(at: session.runtime.appending(path: "vsock.sock"))
        case .fileInsteadOfSocket:
          try files.removeItem(at: control)
          try Data().write(to: control)
        }
        #expect(SessionRecord.trusted(at: session.file) == nil)
      }
    }
  }

  private struct Session {
    let support: URL
    let runtime: URL
    let record: SessionRecord
    var file: URL { support.appending(path: "Session.json") }
  }

    @Test func aRecordNamesItsInstance() throws {
      let id = UUID()
      let folder = FileManager.default.temporaryDirectory
      let managed = SessionRecord(runtime: folder, instance: id, refreshRate: 60)
      let read = try JSONDecoder().decode(
        SessionRecord.self, from: JSONEncoder().encode(managed))
      #expect(read.instance == id)
      #expect(SessionRecord(runtime: folder).instance == nil)
    }

  private func mode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require(attributes[.posixPermissions] as? Int)
  }

  private func withSession(_ test: (Session) throws -> Void) throws {
    let files = FileManager.default
    // Socket paths have a 103-byte limit.
    let root = files.temporaryDirectory.appending(path: "s-\(UUID().uuidString.prefix(8))")
    try PlayerPaths.privateDirectory(root)
    defer {
      do { try files.removeItem(at: root) } catch { Issue.record(error) }
    }
    let support = root.appending(path: "Support", directoryHint: .isDirectory)
    let runtime = root.appending(path: "run", directoryHint: .isDirectory)
    try PlayerPaths.privateDirectory(support)
    try PlayerPaths.privateDirectory(runtime)
    for name in ["control.sock", "vsock.sock"] { try bindSocket(runtime.appending(path: name).path) }
    let session = Session(
      support: support, runtime: runtime, record: SessionRecord(runtime: runtime))
    try session.record.publish(at: session.file)
    try test(session)
  }

  /// The socket file stays after the descriptor closes.
  private func bindSocket(_ path: String) throws {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(descriptor) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    #expect(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    #expect(result == 0)
  }
#endif
