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
        #expect(try access.size(handle) == 0)
        #expect(try access.write(handle, offset: 0, data: Data("x".utf8)) == 1)
        #expect(throws: POSIXError(.EBADF)) { try access.truncate(handle) { false } }
        // Only the close says that the new contents are complete.
        #expect(try Data(contentsOf: url) == original)
        try access.close(handle)
        #expect(try Data(contentsOf: url) == Data("x".utf8))
      }
    }

    @Test func aShareThatEndsDuringAReplacementLeavesTheOriginal() throws {
      try withFolder { root, _ in
        let url = root.appending(path: "note.txt")
        try original.write(to: url)
        var access: FolderAccess? = try FolderAccess(folder: root)
        let id = try #require(try access?.list(access!.root.id).first).id
        let handle = try #require(try access?.open(id, mode: "wt", prepareTruncate: true))
        try access?.truncate(handle) { false }
        _ = try access?.write(handle, offset: 0, data: Data("half of the new".utf8))
        access = nil
        #expect(try Data(contentsOf: url) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["note.txt"])
      }
    }

    @Test func closingAReplacementInASubfolderSavesTheEdits() throws {
      try withFolder { root, access in
        let folder = root.appending(path: "Notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appending(path: "note.txt")
        try original.write(to: url)
        let parent = try #require(try access.list(access.root.id).first)
        let note = try #require(try access.list(parent.id).first)
        let edits = Data("new text".utf8)
        try replace(note.id, in: access, with: edits)
        #expect(try Data(contentsOf: url) == edits)
      }
    }

    @Test func aReplacementKeepsTheFilesAttributesAndItsID() throws {
      try withDocument { url, access, _ in
        let files = FileManager.default
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        try files.setAttributes(
          [.posixPermissions: 0o640, .creationDate: created], ofItemAtPath: url.path)
        #expect(setxattr(url.path, "org.example.tag", "red", 3, 0, 0) == 0)
        // The creation date is part of how the share recognizes a file.
        let id = try #require(try access.list(access.root.id).first).id
        try replace(id, in: access, with: Data("new contents".utf8))

        let attributes = try files.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o640)
        #expect(attributes[.creationDate] as? Date == created)
        #expect(getxattr(url.path, "org.example.tag", nil, 0, 0, 0) == 3)
        let values = try url.resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(values.quarantineProperties != nil)
        #expect(try access.stat(id).size == 12)
        #expect(try access.list(access.root.id).map(\.id) == [id])
        try replace(id, in: access, with: original)
        #expect(try Data(contentsOf: url) == original)
      }
    }

    @Test func anAppReadsBackWhatItJustWrote() throws {
      try withDocument { url, access, id in
        let early = try access.open(id, mode: "r", prepareTruncate: false)
        let writer = try access.open(id, mode: "w", prepareTruncate: true)
        try access.truncate(writer) { false }
        let text = Data("new text".utf8)
        _ = try access.write(writer, offset: 0, data: text)
        // Android can deliver the close after the app opens the file again.
        let late = try access.open(id, mode: "r", prepareTruncate: false)
        for reader in [early, late] {
          #expect(try access.read(reader, offset: 0, size: 100) == text)
        }
        #expect(try access.stat(id).size == 8)
        #expect(try access.list(access.root.id).map(\.size) == [8])
        #expect(try Data(contentsOf: url) == original)
        try access.close(writer)
        for reader in [early, late] {
          #expect(try access.read(reader, offset: 0, size: 100) == text)
          try access.close(reader)
        }
        #expect(try Data(contentsOf: url) == text)
      }
    }

    @Test func aFileThatChangedHandsOnTheMacIsNotReplaced() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("x".utf8))
        let mine = Data("saved on the Mac".utf8)
        try mine.write(to: url, options: .atomic)
        #expect(throws: POSIXError(.ESTALE)) {
          try access.write(handle, offset: 1, data: Data("y".utf8))
        }
        #expect(throws: POSIXError.self) { try access.close(handle) }
        #expect(try Data(contentsOf: url) == mine)
      }
    }

    @Test(arguments: [false, true], [false, true])
    func anEditOnTheMacDuringAReplacementIsKept(keepDate: Bool, sync: Bool) throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("new".utf8))
        let mine = Data((keepDate ? "mine" : "saved on the Mac").utf8)
        let editor = try FileHandle(forWritingTo: url)
        if keepDate {
          try overwriteKeepingDate(editor, with: mine)
        } else {
          try editor.write(contentsOf: mine)
        }
        try editor.close()
        if sync {
          #expect(throws: POSIXError(.ESTALE)) { try access.sync(handle) }
          try access.abandon(handle)
        } else {
          #expect(throws: POSIXError(.ESTALE)) { try access.close(handle) }
        }
        #expect(try Data(contentsOf: url) == mine)
      }
    }

    @Test func aFailedWriteKeepsTheOriginal() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("x".utf8))
        // More than the disk can hold.
        #expect(throws: POSIXError(.EFBIG)) {
          try access.write(handle, offset: 1 << 50, data: Data("y".utf8))
        }
        #expect(throws: POSIXError(.EIO)) {
          try access.write(handle, offset: 1, data: Data("z".utf8))
        }
        #expect(throws: POSIXError(.EIO)) { try access.close(handle) }
        #expect(try Data(contentsOf: url) == original)
        try replace(id, in: access, with: Data("again".utf8))
        #expect(try Data(contentsOf: url) == Data("again".utf8))
      }
    }

    /// It would lose its edits if the first one gave up, after being told that they were saved.
    @Test(arguments: [("rw", false), ("wa", false), ("w", true), ("wt", true), ("rwt", true)])
    func aSecondWriterIsRefusedAndTheFirstSaveArrives(mode: String, replaces: Bool) throws {
      try withDocument { url, access, id in
        let owner = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(owner) { false }
        _ = try access.write(owner, offset: 0, data: Data("one".utf8))
        #expect(throws: POSIXError(.EBUSY)) {
          try access.open(id, mode: mode, prepareTruncate: replaces)
        }
        _ = try access.write(owner, offset: 3, data: Data(" whole save".utf8))
        #expect(try Data(contentsOf: url) == original)
        try access.close(owner)
        #expect(try Data(contentsOf: url) == Data("one whole save".utf8))

        try replace(id, in: access, with: Data("the next one".utf8))
        #expect(try Data(contentsOf: url) == Data("the next one".utf8))
      }
    }

    /// Both opened the file before either emptied it.
    @Test func onlyOneOfTwoWaitingReplacementsGoesOn() throws {
      try withDocument { url, access, id in
        let first = try access.open(id, mode: "wt", prepareTruncate: true)
        let second = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(first) { false }
        #expect(throws: POSIXError(.EBUSY)) { try access.truncate(second) { false } }
        _ = try access.write(first, offset: 0, data: Data("first".utf8))
        try access.abandon(second)
        try access.close(first)
        #expect(try Data(contentsOf: url) == Data("first".utf8))
      }
    }

    @Test func aWriterThatWasThereFirstCannotJoinAReplacement() throws {
      try withDocument { url, access, id in
        let early = try access.open(id, mode: "rw", prepareTruncate: false)
        _ = try access.write(early, offset: 0, data: Data("X".utf8))
        let owner = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(owner) { false }
        _ = try access.write(owner, offset: 0, data: Data("replaced".utf8))
        #expect(throws: POSIXError(.EBUSY)) {
          try access.write(early, offset: 0, data: Data("Y".utf8))
        }
        #expect(throws: POSIXError(.EIO)) { try access.sync(early) }
        try access.close(early)
        #expect(try Data(contentsOf: url) == Data("X".utf8) + original.dropFirst())
        try access.close(owner)
        #expect(try Data(contentsOf: url) == Data("replaced".utf8))
      }
    }

    @Test(arguments: ["w", "wt", "rwt"])
    func abandoningAReplacementKeepsTheOriginal(mode: String) throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: mode, prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("half".utf8))
        let reader = try access.open(id, mode: "r", prepareTruncate: false)
        #expect(try access.read(reader, offset: 0, size: 100) == Data("half".utf8))
        try access.abandon(handle)
        #expect(try Data(contentsOf: url) == original)
        // What it was reading is gone. Opening the file again gives the original.
        #expect(throws: POSIXError.self) { try access.read(reader, offset: 0, size: 100) }
        try access.close(reader)
        let later = try access.open(id, mode: "r", prepareTruncate: false)
        #expect(try access.read(later, offset: 0, size: 100) == original)
        try access.close(later)
        #expect(throws: POSIXError(.EBADF)) { try access.abandon(handle) }

        let editor = try access.open(id, mode: "rw", prepareTruncate: false)
        _ = try access.write(editor, offset: 0, data: Data("X".utf8))
        try access.close(editor)
        #expect(try Data(contentsOf: url) == Data("X".utf8) + original.dropFirst())
      }
    }

    /// The handle goes in every case, or files that failed would use up the share's allowance.
    @Test func abandoningAnyOtherHandleOnlyClosesIt() throws {
      try withFolder { root, _ in
        let url = root.appending(path: "note.txt")
        try original.write(to: url)
        let access = try FolderAccess(folder: root, maximumHandles: 3)
        let id = try #require(try access.list(access.root.id).first).id
        for _ in 0..<4 {
          let reader = try access.open(id, mode: "r", prepareTruncate: false)
          let editor = try access.open(id, mode: "rw", prepareTruncate: false)
          let waiting = try access.open(id, mode: "wt", prepareTruncate: true)
          for handle in [reader, editor, waiting] { try access.abandon(handle) }
        }
        #expect(try Data(contentsOf: url) == original)
        #expect(throws: POSIXError(.EBADF)) { try access.abandon("unknown") }

        // Another handle's replacement goes on.
        let reader = try access.open(id, mode: "r", prepareTruncate: false)
        let owner = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.close(reader)
        try access.truncate(owner) { false }
        _ = try access.write(owner, offset: 0, data: Data("whole".utf8))
        let other = try access.open(id, mode: "r", prepareTruncate: false)
        try access.abandon(other)
        try access.close(owner)
        #expect(try Data(contentsOf: url) == Data("whole".utf8))
      }
    }

    @Test func nothingIsSavedAfterAFailedWrite() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("half".utf8))
        #expect(throws: POSIXError(.EFBIG)) {
          try access.write(handle, offset: 1 << 50, data: Data("y".utf8))
        }
        #expect(throws: POSIXError(.EIO)) { try access.sync(handle) }
        #expect(throws: POSIXError(.EIO)) { try access.close(handle) }
        #expect(try Data(contentsOf: url) == original)
      }
    }

    /// The new contents are gone after the first attempt, so a second one has nothing to save.
    @Test func aFailedSyncIsFinal() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("from Android".utf8))
        try Data("from the Mac".utf8).write(to: url)
        #expect(throws: POSIXError(.ESTALE)) { try access.sync(handle) }
        #expect(throws: POSIXError(.EIO)) { try access.sync(handle) }
        #expect(throws: POSIXError(.EIO)) {
          try access.write(handle, offset: 0, data: Data("x".utf8))
        }
        try access.abandon(handle)
        #expect(try Data(contentsOf: url) == Data("from the Mac".utf8))
      }
    }

    @Test func aSyncedSaveStaysWhenALaterWriteFails() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("synced".utf8))
        try access.sync(handle)
        #expect(throws: POSIXError(.EFBIG)) {
          try access.write(handle, offset: 1 << 50, data: Data("y".utf8))
        }
        try access.abandon(handle)
        #expect(try Data(contentsOf: url) == Data("synced".utf8))
      }
    }

    @Test(arguments: [false, true])
    func aCompletedSaveRemovesItsTemporaryDirectory(sync: Bool) throws {
      try withFolder { root, _ in
        let path = try publishNote(in: root, sync: sync) { save, temporary in
          let published = try Data(contentsOf: save.file)
          #expect(published == Data("new".utf8))
          #expect(FileManager.default.fileExists(atPath: temporary.path))
          #expect(save.finish(.delivered) == nil)
          #expect(!FileManager.default.fileExists(atPath: temporary.path))
        }
        #expect(!FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path))
      }
    }

    @Test(arguments: [false, true])
    func anUnlinkedOriginalLeavesNoEmptyFolder(sync: Bool) throws {
      try withFolder { root, _ in
        let path = try publishNote(in: root, sync: sync) { save, temporary in
          try FileManager.default.removeItem(at: temporary)
          #expect(save.finish(.delivered) == nil)
        }
        let folder = path.deletingLastPathComponent()
        defer { rmdir(folder.path) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
      }
    }

    @Test func cleanupLeavesAnotherFolderAtTheSamePathAlone() throws {
      try withFolder { root, _ in
        let path = try publishNote(in: root, sync: false) { save, temporary in
          let folder = temporary.deletingLastPathComponent()
          try FileManager.default.removeItem(at: folder)
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
          #expect(save.finish(.delivered) == nil)
        }
        #expect(rmdir(path.deletingLastPathComponent().path) == 0)
      }
    }

    @Test func lostConfirmationNeverWritesIntoAReusedFolder() throws {
      try withFolder { root, _ in
        let path = try publishNote(in: root, sync: false) { save, temporary in
          let folder = temporary.deletingLastPathComponent()
          try FileManager.default.removeItem(at: folder)
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
          let location = try #require(save.finish(.lost)?.location)
          let copy = location.url
          defer { removeTemporaryNote(copy) }
          #expect(location.isCurrent)
          #expect(copy.deletingLastPathComponent() != folder)
          #expect(try Data(contentsOf: copy) == original)
          #expect(try Data(contentsOf: save.file) == Data("new".utf8))
        }
        #expect(rmdir(path.deletingLastPathComponent().path) == 0)
      }
    }

    @Test(arguments: [false, true])
    func lostConfirmationKeepsTheOriginalAfterALaterMacSave(sync: Bool) throws {
      try withFolder { root, _ in
        let path = try publishNote(in: root, sync: sync) { save, temporary in
          #expect(try Data(contentsOf: temporary) == original)
          try Data("later edit".utf8).write(to: save.file)
          let previous = save.finish(.lost)
          #expect(previous?.location?.url == temporary)
          #expect(previous?.edited == false)
          #expect(try Data(contentsOf: save.file) == Data("later edit".utf8))
        }
        defer { removeTemporaryNote(path) }
        #expect(try Data(contentsOf: path) == original)
      }
    }

    @Test(arguments: [false, true])
    func anEditDuringReplacementSurvivesEvenWhenItsDateIsRestored(sync: Bool) throws {
      for reply in [FolderAccess.Replacement.Reply.delivered, .lost] {
        try checkOpenEditor(sync: sync, reply: reply, edit: .duringRename)
      }
    }

    @Test(arguments: [false, true], [false, true])
    func anInaccessibleFolderOnlyReportsTheOriginal(sync: Bool, replaced: Bool) throws {
      try withFolder { root, _ in
        let other = Data("unrelated".utf8)
        let path = try publishNote(in: root, sync: sync) { save, temporary in
          if replaced { try other.write(to: temporary, options: .atomic) }
          let folder = temporary.deletingLastPathComponent().path
          try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
          defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
          }
          let recovered = save.finish(.lost)
          #expect(recovered?.location?.url == (replaced ? nil : temporary))
          if !replaced {
            let location = try #require(recovered?.location)
            #expect(!location.isCurrent)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            #expect(location.isCurrent)
          }
        }
        guard FileManager.default.fileExists(atPath: path.path) else {
          Issue.record("Cleanup removed an original it couldn't check.")
          return
        }
        defer { removeTemporaryNote(path) }
        #expect(try Data(contentsOf: path) == (replaced ? other : original))
      }
    }

    @Test(arguments: [false, true])
    func recoveryKeepsAnEditThroughAnOpenMacFile(sync: Bool) throws {
      for reply in [FolderAccess.Replacement.Reply.delivered, .lost] {
        try checkOpenEditor(sync: sync, reply: reply, edit: .append)
        try checkOpenEditor(sync: sync, reply: reply, edit: .restoreDate)
      }
    }

    private enum Edit { case append, restoreDate, duringRename }

    private func checkOpenEditor(
      sync: Bool, reply: FolderAccess.Replacement.Reply, edit: Edit
    ) throws {
      try withFolder { root, _ in
        var editor: FileHandle?
        let data = Data((edit == .append ? " from the Mac" : "mine").utf8)
        func writeEdit() throws {
          let handle = try #require(editor)
          if edit == .append {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
          } else {
            try overwriteKeepingDate(handle, with: data)
          }
          try handle.close()
        }
        let path = try publishNote(
          in: root, sync: sync,
          beforeSave: { url in editor = try FileHandle(forWritingTo: url) },
          afterRename: { if edit == .duringRename { try writeEdit() } }
        ) { save, temporary in
          if edit != .duringRename { try writeEdit() }
          let previous = save.finish(reply)
          #expect(previous?.location?.url == temporary)
          #expect(previous?.edited == true)
          #expect(try Data(contentsOf: save.file) == Data("new".utf8))
        }
        guard FileManager.default.fileExists(atPath: path.path) else {
          Issue.record("The Mac edit disappeared.")
          return
        }
        defer { removeTemporaryNote(path) }
        #expect(try Data(contentsOf: path) == (edit == .append ? original + data : data))
      }
    }

    @Test(arguments: ["w", "wt", "rwt"])
    func aVolumeWithoutSwapsRefusesOnlyNonemptyReplacements(mode: String) throws {
      try withFolder { root, _ in
        let access = try FolderAccess(folder: root, supportsSwap: false) { _, _, _ in
          Issue.record("Tried to swap files on a volume without swap support.")
          return false
        }
        let note = try access.create(parent: access.root.id, name: "note.txt", directory: false)
        let url = root.appending(path: note.name)
        let first = try access.open(note.id, mode: mode, prepareTruncate: true)
        try access.truncate(first) { false }
        _ = try access.write(first, offset: 0, data: original)
        #expect(try access.close(first) == nil)

        let pending = try access.open(note.id, mode: mode, prepareTruncate: true)
        let refusal = #expect(throws: FolderAccess.SwapUnavailable.self) {
          try access.truncate(pending) { false }
        }
        #expect(refusal?.file == url)
        try access.abandon(pending)
        #expect(try Data(contentsOf: url) == original)

        let edit = try access.open(note.id, mode: "rw", prepareTruncate: false)
        _ = try access.write(edit, offset: 0, data: Data("X".utf8))
        #expect(try access.sync(edit) == nil)
        try access.close(edit)
        let append = try access.open(note.id, mode: "wa", prepareTruncate: false)
        _ = try access.write(append, offset: 0, data: Data("!".utf8))
        try access.close(append)
        #expect(try Data(contentsOf: url) == Data("Xbcd!".utf8))
      }
    }

    @Test(arguments: [ENOTSUP, EOPNOTSUPP, EINVAL], [false, true])
    func aRefusedSwapNeverFallsBackToRename(failure: Int32, sync: Bool) throws {
      try withFolder { root, _ in
        let url = root.appending(path: "note.txt")
        try original.write(to: url)
        var temporary: URL?
        var attempts = 0
        let access = try FolderAccess(folder: root) { source, _, _ in
          temporary = URL(filePath: source)
          attempts += 1
          errno = failure
          return false
        }
        let id = try #require(try access.list(access.root.id).first).id
        let handle = try access.open(id, mode: "wt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("new".utf8))
        let refusal = #expect(throws: FolderAccess.SwapUnavailable.self) {
          _ = try sync ? access.sync(handle) : access.close(handle)
        }
        #expect(refusal?.file == url)
        #expect(attempts == 1)
        #expect(try Data(contentsOf: url) == original)
        #expect(try access.stat(id).size == original.count)
        let folder = try #require(temporary).deletingLastPathComponent()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        if sync {
          #expect(throws: POSIXError(.EIO)) { try access.sync(handle) }
          #expect(try access.close(handle) == nil)
        }
        #expect(attempts == 1)
      }
    }

    @Test(arguments: [false, true])
    func aMacSaveDuringAnUnsupportedSwapWins(atomic: Bool) throws {
      try withFolder { root, _ in
        let url = root.appending(path: "note.txt")
        let edited = Data("new Mac text".utf8)
        try original.write(to: url)
        let access = try FolderAccess(folder: root) { _, _, _ in
          do {
            try edited.write(to: url, options: atomic ? .atomic : [])
          } catch {
            Issue.record(error)
          }
          errno = ENOTSUP
          return false
        }
        let id = try #require(try access.list(access.root.id).first).id
        #expect(throws: FolderAccess.SwapUnavailable.self) {
          try replace(id, in: access, with: Data("from Android".utf8))
        }
        #expect(try Data(contentsOf: url) == edited)
      }
    }

    enum Conflict: CaseIterable {
      case originalEdited, atomicSave, unrelated, bothEdited, editDuringRollback
    }

    @Test(arguments: Conflict.allCases)
    func rollbackOnlyDiscardsAnUnchangedDraft(_ conflict: Conflict) throws {
      try withFolder { root, _ in
        let url = root.appending(path: "note.txt")
        let edited = Data("Mac edit".utf8)
        let android = Data("new".utf8)
        let later = Data("Mac".utf8)
        let other = Data("unrelated".utf8)
        try original.write(to: url)
        var temporary: URL?
        var swaps = 0
        let access = try FolderAccess(folder: root) { source, folder, name in
          let path = URL(filePath: source)
          temporary = path
          do {
            if swaps == 0 && conflict == .atomicSave { try edited.write(to: url, options: .atomic) }
            if swaps == 1 && conflict == .editDuringRollback {
              let editor = try FileHandle(forWritingTo: url)
              try overwriteKeepingDate(editor, with: later)
              try editor.close()
            }
            guard FolderAccess.swapFiles(source, folder, name) else { return false }
            swaps += 1
            guard swaps == 1 else { return true }
            switch conflict {
            case .atomicSave: break
            case .unrelated: try other.write(to: path, options: .atomic)
            case .originalEdited, .bothEdited, .editDuringRollback: try edited.write(to: path)
            }
            if conflict == .bothEdited {
              let editor = try FileHandle(forWritingTo: url)
              try overwriteKeepingDate(editor, with: later)
              try editor.close()
            }
          } catch {
            Issue.record(error)
          }
          return true
        }
        let id = try #require(try access.list(access.root.id).first).id
        if conflict == .originalEdited {
          #expect(throws: POSIXError(.ESTALE)) { try replace(id, in: access, with: android) }
        } else {
          let warning = #expect(throws: FolderAccess.SaveConflict.self) {
            try replace(id, in: access, with: android)
          }
          #expect(warning?.file == url)
          #expect(warning?.folder?.url == temporary?.deletingLastPathComponent())
        }
        let path = try #require(temporary)
        let restored = conflict == .originalEdited || conflict == .editDuringRollback
        #expect(swaps == (restored ? 2 : 1))
        let shared = restored ? edited : (conflict == .bothEdited ? later : android)
        #expect(try Data(contentsOf: url) == shared)
        if conflict == .originalEdited {
          #expect(!FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path))
        } else {
          defer { removeTemporaryNote(path) }
          let kept = conflict == .unrelated ? other : (restored ? later : edited)
          #expect(try Data(contentsOf: path) == kept)
        }
      }
    }

    @Test(arguments: [FolderAccess.Replacement.Reply.delivered, .lost])
    func recoveryNeverClaimsAnUnrelatedFile(reply: FolderAccess.Replacement.Reply) throws {
      try withFolder { root, _ in
        let other = Data("another file".utf8)
        let path = try publishNote(in: root, sync: false) { save, temporary in
          try other.write(to: temporary, options: .atomic)
          let previous = save.finish(reply)
          if reply == .lost, let copy = previous?.location?.url, copy != temporary {
            defer { removeTemporaryNote(copy) }
            #expect(previous?.location?.isCurrent == true)
            #expect(try Data(contentsOf: copy) == original)
          } else if reply == .lost {
            Issue.record("The original needs a separate recovery file.")
          } else {
            #expect(previous == nil)
          }
          #expect(try Data(contentsOf: save.file) == Data("new".utf8))
        }
        defer { removeTemporaryNote(path) }
        #expect(try Data(contentsOf: path) == other)
      }
    }

    @Test(arguments: [FolderAccess.Replacement.Reply.delivered, .lost])
    func aDisplacedMacEditGetsAnotherName(reply: FolderAccess.Replacement.Reply) throws {
      try withFolder { root, _ in
        var editor: FileHandle?
        let edited = Data("mine".utf8)
        let other = Data("unrelated".utf8)
        let path = try publishNote(
          in: root, sync: true,
          beforeSave: { editor = try FileHandle(forWritingTo: $0) }
        ) { save, temporary in
          try other.write(to: temporary, options: .atomic)
          try overwriteKeepingDate(try #require(editor), with: edited)
          try editor?.close()
          let previous = save.finish(reply)
          #expect(previous?.edited == true)
          if let copy = previous?.location?.url, copy != temporary {
            defer { removeTemporaryNote(copy) }
            #expect(previous?.location?.isCurrent == true)
            #expect(try Data(contentsOf: copy) == edited)
          } else {
            Issue.record("The edited original needs a separate recovery file.")
          }
          #expect(try Data(contentsOf: save.file) == Data("new".utf8))
        }
        defer { removeTemporaryNote(path) }
        #expect(try Data(contentsOf: path) == other)
      }
    }

    @Test func aConfirmedSaveReportsWhenItCannotKeepTheMacEdit() throws {
      try withFolder { root, _ in
        var editor: FileHandle?
        let path = try publishNote(
          in: root, sync: true,
          beforeSave: { editor = try FileHandle(forWritingTo: $0) }
        ) { save, temporary in
          // Force recovery from the open descriptor and deny creation of the copy.
          try FileManager.default.removeItem(at: temporary)
          try editor?.write(contentsOf: Data("A longer note from a Mac app".utf8))
          try editor?.close()
          let folder = temporary.deletingLastPathComponent().path
          try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
          defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
          }
          let previous = try #require(save.finish(.delivered))
          #expect(previous.edited)
          #expect(previous.location == nil)
          #expect(try Data(contentsOf: save.file) == Data("new".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: path.deletingLastPathComponent().path))
      }
    }

    @Test func aConfirmedSaveReportsAnOriginalItCouldNotRemove() throws {
      try withFolder { root, _ in
        let path = try publishNote(in: root, sync: false) { save, temporary in
          let folder = temporary.deletingLastPathComponent().path
          try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
          defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
          }
          let previous = try #require(save.finish(.delivered))
          #expect(previous.location?.url == temporary)
          #expect(!previous.edited)
        }
        defer { removeTemporaryNote(path) }
        #expect(try Data(contentsOf: path) == original)
      }
    }

    /// Record the temporary path without changing how the swap works.
    private func publishNote(
      in root: URL, sync: Bool, beforeSave: (URL) throws -> Void = { _ in },
      afterRename: @escaping () throws -> Void = {},
      check: (FolderAccess.Replacement, URL) throws -> Void
    ) throws -> URL {
      try original.write(to: root.appending(path: "note.txt"))
      var draftPath: String?
      let access = try FolderAccess(folder: root) { source, folder, name in
        draftPath = source
        guard FolderAccess.swapFiles(source, folder, name) else { return false }
        do { try afterRename() } catch { Issue.record(error) }
        return true
      }
      let id = try #require(try access.list(access.root.id).first).id
      let handle = try access.open(id, mode: "wt", prepareTruncate: true)
      try access.truncate(handle) { false }
      _ = try access.write(handle, offset: 0, data: Data("new".utf8))
      try beforeSave(root.appending(path: "note.txt"))
      let save = try #require(try sync ? access.sync(handle) : access.close(handle))
      let path = URL(filePath: try #require(draftPath))
      try check(save, path)
      if sync { #expect(try access.close(handle) == nil) }
      return path
    }

    private func removeTemporaryNote(_ url: URL) {
      #expect(unlink(url.path) == 0)
      #expect(rmdir(url.deletingLastPathComponent().path) == 0)
    }

    @Test func askingForTheDiskPublishesWhatIsThere() throws {
      try withDocument { url, access, id in
        let handle = try access.open(id, mode: "rwt", prepareTruncate: true)
        try access.truncate(handle) { false }
        _ = try access.write(handle, offset: 0, data: Data("one".utf8))
        try access.sync(handle)
        #expect(try Data(contentsOf: url) == Data("one".utf8))
        _ = try access.write(handle, offset: 3, data: Data(" two".utf8))
        #expect(try access.read(handle, offset: 0, size: 100) == Data("one two".utf8))
        try access.close(handle)
        #expect(try Data(contentsOf: url) == Data("one two".utf8))
      }
    }

    @Test func aFolderThatTakesNoNewFilesRefusesBeforeAnythingIsLost() throws {
      try withDocument { url, access, id in
        let files = FileManager.default
        let folder = url.deletingLastPathComponent().path
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        let handle = try access.open(id, mode: "w", prepareTruncate: true)
        #expect(throws: POSIXError(.EACCES)) { try access.truncate(handle) { false } }
        try access.close(handle)
        #expect(try Data(contentsOf: url) == original)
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
        for offset in [Int64.max - 1, 1 << 50] {
          // A failed write is final for its handle.
          let handle = try access.open(id, mode: "rw", prepareTruncate: false)
          #expect(throws: POSIXError(.EFBIG)) {
            try access.write(handle, offset: offset, data: Data("x".utf8))
          }
          try access.abandon(handle)
        }
        #expect(try Data(contentsOf: url) == original)
        let handle = try access.open(id, mode: "rw", prepareTruncate: false)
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

  /// Simulate a Mac copy that preserves the file size and modification date.
  func overwriteKeepingDate(_ file: FileHandle, with data: Data) throws {
    var before = Darwin.stat()
    try #require(fstat(file.fileDescriptor, &before) == 0)
    try #require(data.count == before.st_size)
    try file.write(contentsOf: data)
    let dates = [before.st_atimespec, before.st_mtimespec]
    try #require(futimens(file.fileDescriptor, dates) == 0)
  }

  private func withDocument(_ test: (URL, FolderAccess, String) throws -> Void) throws {
    try withFolder { root, access in
      let url = root.appending(path: "note.txt")
      try original.write(to: url)
      let entries = try access.list(access.root.id)
      let note = try #require(entries.first { $0.name == url.lastPathComponent })
      try test(url, access, note.id)
    }
  }

  private func replace(_ id: String, in access: FolderAccess, with data: Data) throws {
    let handle = try access.open(id, mode: "wt", prepareTruncate: true)
    try access.truncate(handle) { false }
    #expect(try access.write(handle, offset: 0, data: data) == data.count)
    try access.close(handle)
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
