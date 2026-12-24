#if os(macOS)
  import Darwin
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Shared Mac folder")
  struct FolderAccessTests {
    @Test func listingShowsOrdinaryFilesAndFoldersOnly() throws {
      try withFolder { root, access in
        let files = FileManager.default
        let note = root.appending(path: "note.txt")
        try original.write(to: note)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try files.setAttributes([.modificationDate: date], ofItemAtPath: note.path)
        for name in ["Notes", "Example.app"] {
          try files.createDirectory(
            at: root.appending(path: name), withIntermediateDirectories: false)
        }
        try original.write(to: root.appending(path: ".hidden"))
        try files.createSymbolicLink(
          at: root.appending(path: "shortcut.txt"), withDestinationURL: note)
        let linked = root.appending(path: "linked.txt")
        try original.write(to: linked)
        try files.linkItem(at: linked, to: root.appending(path: "another.txt"))
        let executable = root.appending(path: "tool")
        try original.write(to: executable)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let entries = try access.list(access.root.id)
        #expect(entries.map(\.name).sorted() == ["Notes", "note.txt"])
        let document = try #require(entries.first { $0.name == "note.txt" })
        #expect(!document.directory)
        #expect(document.writable)
        #expect(document.size == Int64(original.count))
        #expect(document.modified == 1_700_000_000_000)
        let folder = try #require(entries.first { $0.name == "Notes" })
        #expect(folder.directory)
        #expect(try access.list(folder.id).isEmpty)
      }
    }

    @Test func documentIDsAndHandlesBelongToOneShare() throws {
      try withDocument { url, access, id in
        #expect(try access.list(access.root.id).map(\.id) == [id])
        #expect(try access.stat(id).name == url.lastPathComponent)
        let handle = try access.open(id, mode: "r", prepareTruncate: false)

        let next = try FolderAccess(folder: url.deletingLastPathComponent())
        #expect(next.root.id != access.root.id)
        let entries = try next.list(next.root.id)
        let sameFile = try #require(entries.first)
        #expect(sameFile.name == url.lastPathComponent)
        #expect(sameFile.id != id)
        #expect(throws: POSIXError(.ENOENT)) { try next.stat(id) }
        #expect(throws: POSIXError(.EBADF)) { try next.size(handle) }
        #expect(try access.size(handle) == Int64(original.count))
        try access.close(handle)
      }
    }

    @Test func readsRespectOffsetsAndEndOfFileUntilClose() throws {
      try withDocument { _, access, id in
        let handle = try access.open(id, mode: "r", prepareTruncate: false)
        #expect(try access.read(handle, offset: 2, size: 8) == Data("cd".utf8))
        #expect(try access.read(handle, offset: 0, size: 2) == Data("ab".utf8))
        #expect(try access.read(handle, offset: 4, size: 1).isEmpty)
        #expect(throws: POSIXError(.EBADF)) {
          try access.write(handle, offset: 0, data: original)
        }
        try access.close(handle)
        #expect(throws: POSIXError(.EBADF)) { try access.read(handle, offset: 0, size: 1) }
        #expect(throws: POSIXError(.EBADF)) { try access.close(handle) }
      }
    }

    @Test func editingAndAppendingPersistOnTheMac() throws {
      try withDocument { url, access, id in
        let edit = try access.open(id, mode: "rw", prepareTruncate: false)
        #expect(try access.write(edit, offset: 1, data: Data("XY".utf8)) == 2)
        #expect(try access.read(edit, offset: 0, size: 4) == Data("aXYd".utf8))
        try access.sync(edit)
        try access.close(edit)
        #expect(try Data(contentsOf: url) == Data("aXYd".utf8))
        let values = try url.resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(values.quarantineProperties != nil)

        let append = try access.open(id, mode: "wa", prepareTruncate: false)
        #expect(try access.write(append, offset: 0, data: Data("!".utf8)) == 1)
        #expect(try access.size(append) == 5)
        try access.close(append)
        #expect(try access.stat(id).size == 5)
        #expect(try Data(contentsOf: url) == Data("aXYd!".utf8))
      }
    }

    @Test func createsANestedDocumentAndReportsItsAncestors() throws {
      try withFolder { root, access in
        let folder = try access.create(parent: access.root.id, name: "Notes", directory: true)
        let note = try access.create(parent: folder.id, name: "draft.txt", directory: false)
        #expect(folder.directory)
        #expect(!note.directory)
        #expect(note.size == 0)
        #expect(try access.list(access.root.id).map(\.id) == [folder.id])
        #expect(try access.list(folder.id).map(\.id) == [note.id])
        #expect(try access.child(note.id, of: folder.id))
        #expect(try access.child(note.id, of: access.root.id))
        #expect(try !access.child(folder.id, of: note.id))
        let url = root.appending(path: "Notes/draft.txt")
        #expect(try Data(contentsOf: url).isEmpty)
        let values = try url.resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(values.quarantineProperties != nil)
      }
    }

    @Test(arguments: ["w", "wt", "rwt"])
    func truncationWaitsForConfirmation(mode: String) throws {
      try withDocument { url, access, id in
        let pending = try access.open(id, mode: mode, prepareTruncate: true)
        #expect(try access.size(pending) == 0)
        #expect(throws: POSIXError(.EBADF)) {
          try access.write(pending, offset: 0, data: Data("x".utf8))
        }
        try access.close(pending)
        #expect(try Data(contentsOf: url) == original)

        let handle = try access.open(id, mode: mode, prepareTruncate: true)
        #expect(try Data(contentsOf: url) == original)
        try access.truncate(handle) { false }
        #expect(try Data(contentsOf: url).isEmpty)
        #expect(try access.write(handle, offset: 0, data: Data("x".utf8)) == 1)
        #expect(throws: POSIXError(.EBADF)) { try access.truncate(handle) { false } }
        try access.close(handle)
        #expect(try Data(contentsOf: url) == Data("x".utf8))
      }
    }

    @Test func cancellingTruncationPreservesTheOriginalBytes() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "rwt", prepareTruncate: true)
        #expect(throws: CancellationError.self) { try access.truncate(handle) { true } }
        try access.close(handle)
        #expect(try Data(contentsOf: url) == original)
      }
    }
  }

  @Suite("Shared Mac folder limits")
  struct FolderLimitTests {
    @Test func openFilesAreLimitedUntilOneCloses() throws {
      try withFolder { root, _ in
        try original.write(to: root.appending(path: "note.txt"))
        let access = try FolderAccess(folder: root, maximumHandles: 2)
        let id = try #require(try access.list(access.root.id).first).id
        let first = try access.open(id, mode: "r", prepareTruncate: false)
        // A handle that is still waiting to truncate holds a descriptor as well.
        _ = try access.open(id, mode: "w", prepareTruncate: true)
        #expect(throws: POSIXError(.EMFILE)) {
          try access.open(id, mode: "r", prepareTruncate: false)
        }
        try access.close(first)
        _ = try access.open(id, mode: "r", prepareTruncate: false)
      }
    }

    @Test func theDefaultLimitLeavesHalfTheDescriptorsForTheApp() {
      var limit = rlimit()
      #expect(getrlimit(RLIMIT_NOFILE, &limit) == 0)
      #expect(GuestLimits.folderHandles > 0)
      #expect(GuestLimits.folderHandles <= Int(clamping: limit.rlim_cur) / 2)
    }

    @Test func registeredFilesAreLimited() throws {
      try withFolder { root, _ in
        // The shared folder itself counts.
        let access = try FolderAccess(folder: root, maximumNodes: 3)
        let folder = try access.create(parent: access.root.id, name: "Notes", directory: true)
        let note = try access.create(parent: folder.id, name: "a.txt", directory: false)
        for directory in [false, true] {
          #expect(throws: POSIXError(.ENOMEM)) {
            try access.create(parent: folder.id, name: "b", directory: directory)
          }
        }
        let names = try FileManager.default.contentsOfDirectory(
          atPath: root.appending(path: "Notes").path)
        #expect(names == ["a.txt"])
        // Known files still work, but a partial listing must not look complete.
        #expect(try access.list(folder.id).map(\.id) == [note.id])
        try original.write(to: root.appending(path: "Notes/c.txt"))
        #expect(throws: POSIXError(.ENOMEM)) { try access.list(folder.id) }
        #expect(try access.stat(note.id).name == "a.txt")
      }
    }

    @Test func writesPastWhatTheDiskCanHoldAreRefused() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "rw", prepareTruncate: false)
        for offset in [Int64.max - 1, 1 << 50] {
          #expect(throws: POSIXError(.EFBIG)) {
            try access.write(handle, offset: offset, data: Data("x".utf8))
          }
        }
        #expect(try Data(contentsOf: url) == original)
        // A gap that the disk has room for is ordinary.
        #expect(try access.write(handle, offset: 1 << 20, data: Data("x".utf8)) == 1)
        #expect(try access.size(handle) == 1 << 20 + 1)
        try access.close(handle)
      }
    }

    @Test(arguments: [false, true])
    func aFailedCreateLeavesNothingBehind(directory: Bool) throws {
      try withFolder { root, access in
        // New items inherit a rule that fails the checks after creation, as a volume that cannot
        // quarantine files would.
        let rule = directory ? "deny list,directory_inherit" : "deny write,file_inherit"
        let chmod = try Process.run(
          URL(filePath: "/bin/chmod"),
          arguments: ["+a", "user:\(NSUserName()) \(rule),only_inherit", root.path])
        chmod.waitUntilExit()
        #expect(chmod.terminationStatus == 0)
        #expect(throws: POSIXError.self) {
          try access.create(parent: access.root.id, name: "Draft", directory: directory)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(try access.list(access.root.id).isEmpty)
      }
    }
  }

  private let original = Data("abcd".utf8)

  private func withDocument(_ test: (URL, FolderAccess, String) throws -> Void) throws {
    try withFolder { root, access in
      let url = root.appending(path: "note.txt")
      try original.write(to: url)
      let entries = try access.list(access.root.id)
      let note = try #require(entries.first { $0.name == url.lastPathComponent })
      try test(url, access, note.id)
    }
  }

  private func withFolder(_ test: (URL, FolderAccess) throws -> Void) throws {
    let files = FileManager.default
    // Foundation can shorten /private/var back to /var, a symlink on macOS.
    let path = try #require(realpath(files.temporaryDirectory.path, nil))
    defer { free(path) }
    let root = URL(filePath: String(cString: path), directoryHint: .isDirectory).appending(
      path: "Emulatte-\(UUID().uuidString)", directoryHint: .isDirectory)
    try files.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
      do { try files.removeItem(at: root) } catch { Issue.record(error) }
    }
    try test(root, FolderAccess(folder: root))
  }
#endif
