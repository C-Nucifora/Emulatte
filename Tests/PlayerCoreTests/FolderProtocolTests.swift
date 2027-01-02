#if os(macOS)
  import Darwin
  import EngineClient
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Shared folder protocol", .timeLimit(.minutes(1)))
  struct FolderProtocolTests {
    @Test(arguments: [false, true], [false, true])
    func anIdleShareFollowsTheOriginalFolderAndItsParents(
      duringAttach: Bool, moveParent: Bool
    ) async throws {
      try await withTemporaryFolder { folder in
        let root = try selectedFolder(folder)
        let parent = root.appending(path: "Parent")
        let selected = parent.appending(path: "Shared")
        let original = moveParent ? parent : selected
        let away = root.appending(path: "Away")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        @Sendable func replace() throws {
          let files = FileManager.default
          try files.moveItem(at: original, to: away)
          try files.createDirectory(at: selected, withIntermediateDirectories: true)
        }
        try await withGuest(
          script: { guest in
            _ = try guest.folderFrame()
            if duringAttach { try replace() }
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in
            let (events, changes) = AsyncStream.makeStream(of: Bool.self)
            let share = Task {
              defer { changes.finish() }
              try await client.shareFolder(
                selected, onAvailabilityChange: { changes.yield($0) }, connected: {})
            }
            defer { share.cancel() }
            try await bounded {
              let files = FileManager.default
              var updates = events.makeAsyncIterator()
              // No requests from Android should be needed to update the sharing row.
              try #require(await updates.next() == !duringAttach)
              if !duringAttach {
                try replace()
                try #require(await updates.next() == false)
              }
              try files.removeItem(at: original)
              try files.moveItem(at: away, to: original)
              try #require(await updates.next() == true)
              try files.removeItem(at: selected)
              try #require(await updates.next() == false)
              share.cancel()
              await #expect(throws: CancellationError.self) { try await share.value }
            }
          })
      }
    }

    @Test func stoppingAnIdleShareClosesTheConnectionAndRetiresItsRoot() async throws {
      try await withTemporaryFolder { folder in
        let selected = try selectedFolder(folder)
        let firstRoot = Mutex<String?>(nil)
        try await withGuest(
          script: { guest in
            let attachment = try guest.folderFrame()
            guard attachment.op == "folder.attach", let root = attachment.root else {
              throw GuestPeerError("Expected a folder attachment.")
            }
            firstRoot.withLock { $0 = root.id }
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in
            let (events, ready) = AsyncStream.makeStream(of: Bool.self)
            let share = Task {
              defer { ready.finish() }
              try await client.shareFolder(selected) { ready.yield(true) }
            }
            defer { share.cancel() }
            let result = try await bounded {
              try #require(await events.first { _ in true } == true)
              share.cancel()
              return await share.result
            }
            #expect(throws: CancellationError.self) { try result.get() }
          })

        let old = try #require(firstRoot.withLock { $0 })
        try await withFolder(folder) { guest, root in
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.reply(#"{"v":1,"op":"stat","id":"\#(old)"}"#)
          try guest.expectRequest([
            "v": 1, "ok": false, "error": "The Mac could not complete the file operation.",
          ])
          try guest.reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
          try guest.expectRequest(["v": 1, "ok": true, "done": true])
        }
      }
    }

    @Test func aRejectedWriteDoesNotInterruptTheNextRead() async throws {
      try await withTemporaryFolder { folder in
        let file = folder.appending(path: "notes.txt")
        let contents = Data([0x41, 0, 0xff, 0x0a])
        try contents.write(to: file)
        try await withFolder(folder) { guest, root in
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
          let id = try guest.fileID(name: "notes.txt", size: contents.count)
          try guest.expectRequest(["v": 1, "ok": true, "done": true])
          let handle = try guest.openFile(id, mode: "r")

          try guest.writeFile(Data([0, 0, 0, 0]), to: handle)
          try guest.expectRequest([
            "v": 1, "ok": false, "error": "The Mac could not complete the file operation.",
          ])

          try guest.reply(#"{"v":1,"op":"read","handle":"\#(handle)","offset":1,"size":8}"#)
          try guest.expectRequest(["v": 1, "ok": true, "size": 3])
          guard try guest.read(3) == contents.dropFirst() else {
            throw GuestPeerError("The guest read the wrong bytes at offset 1.")
          }
          try guest.reply(#"{"v":1,"op":"close","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
        }
        #expect(try Data(contentsOf: file) == contents)
      }
    }

    @Test func aConnectionLostDuringAReplacementLeavesTheOriginal() async throws {
      try await withTemporaryFolder { folder in
        let file = folder.appending(path: "notes.txt")
        let contents = Data("years of notes".utf8)
        try contents.write(to: file)
        try await withFolder(folder) { guest, root in
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
          let id = try guest.fileID(name: "notes.txt", size: contents.count)
          try guest.expectRequest(["v": 1, "ok": true, "done": true])
          let handle = try guest.openFile(id, mode: "wt", op: "prepare")
          try guest.reply(#"{"v":1,"op":"truncate","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
          try guest.writeFile(Data("new".utf8), to: handle)
          try guest.expectRequest(["v": 1, "ok": true, "size": 3])
        }
        #expect(try Data(contentsOf: file) == contents)
      }
    }

    @Test(arguments: ["sync", "close"], [false, true])
    func aConfirmedReplacementKeepsServingTheSameFolder(op: String, confirm: Bool) async throws {
      try await withTemporaryFolder { folder in
        let file = folder.appending(path: "notes.txt")
        try Data("old".utf8).write(to: file)
        let deadline = ManualDeadline()
        let save: @Sendable (GuestConnection, String) throws -> Void = { guest, root in
          let handle = try guest.replaceNote(root, op: op, confirm: confirm)
          if confirm {
            let receipt = try guest.saveReceipt()
            try guest.reply(#"{"v":1,"receipt":"\#(receipt)"}"#)
          } else {
            try guest.expectRequest(["v": 1, "ok": true])
          }
          // The receipt has no reply. A later close after sync needs no receipt either.
          if op == "sync" {
            try guest.reply(#"{"v":1,"op":"close","handle":"\#(handle)","confirm":true}"#)
            try guest.expectRequest(["v": 1, "ok": true])
          }
          try guest.reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
          let id = try guest.fileID(name: "notes.txt", size: 3)
          try guest.expectRequest(["v": 1, "ok": true, "done": true])
          // Once the listing arrives, a late timer must not close an idle share.
          deadline.fire()
          let reader = try guest.openFile(id, mode: "r")
          try guest.reply(#"{"v":1,"op":"close","handle":"\#(reader)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
        }
        try await QueueDeadline.$schedule.withValue(deadline.schedule) {
          try await withFolder(folder, script: save)
        }
        #expect(deadline.limit == (confirm ? GuestLimits.reply : nil))
        #expect(try Data(contentsOf: file) == Data("new".utf8))
      }
    }

    @Test(arguments: ["sync", "close"], [false, true])
    func aMacEditBeforeTheReceiptWarnsAndKeepsSharing(op: String, keepDate: Bool) async throws {
      try await withTemporaryFolder { folder in
        let file = try selectedFolder(folder).appending(path: "notes.txt")
        try Data("old".utf8).write(to: file)
        let warnings = Mutex<[GuestClient.SaveWarning]>([])
        try await withFolder(
          folder, onSaveWarning: { warning in warnings.withLock { $0.append(warning) } }
        ) { guest, root in
          let editor = try FileHandle(forWritingTo: file)
          let handle = try guest.replaceNote(root, op: op)
          let receipt = try guest.saveReceipt()
          if keepDate {
            try overwriteKeepingDate(editor, with: Data("Mac".utf8))
          } else {
            try editor.seekToEnd()
            try editor.write(contentsOf: Data(" edited".utf8))
          }
          try editor.close()
          try guest.reply(#"{"v":1,"receipt":"\#(receipt)"}"#)
          if op == "sync" {
            try guest.reply(#"{"v":1,"op":"close","handle":"\#(handle)","confirm":true}"#)
            try guest.expectRequest(["v": 1, "ok": true])
          }
          try guest.reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
          _ = try guest.fileID(name: "notes.txt", size: 3)
          try guest.expectRequest(["v": 1, "ok": true, "done": true])
        }
        // No extra wait for the main queue. Quit can proceed once sharing ends.
        let received = warnings.withLock { $0 }
        #expect(received.count == 1)
        let warning = try #require(received.first)
        let previous = try #require(warning.original)
        #expect(warning.location?.isCurrent == true)
        defer {
          #expect(unlink(previous.path) == 0)
          #expect(rmdir(previous.deletingLastPathComponent().path) == 0)
        }
        #expect(warning.file == file)
        #expect(warning.message.contains(file.path))
        #expect(warning.message.contains(previous.path))
        #expect(!warning.message.contains("didn’t confirm"))
        #expect(try Data(contentsOf: previous) == Data((keepDate ? "Mac" : "old edited").utf8))
        #expect(try Data(contentsOf: file) == Data("new".utf8))
      }
    }

    @Test(arguments: ["truncate", "sync", "close"])
    func anUnavailableSwapReportsFailureAndKeepsSharing(op: String) async throws {
      try await withTemporaryFolder { folder in
        let selected = try selectedFolder(folder)
        let file = selected.appending(path: "notes.txt")
        try Data("old".utf8).write(to: file)
        let warnings = Mutex<[GuestClient.SaveWarning]>([])
        try await withGuest(
          script: { guest in
            guard let root = try guest.folderFrame().root else {
              throw GuestPeerError("Expected a folder attachment.")
            }
            let handle = try guest.replaceNote(root.id, op: op)
            try guest.expectRequest([
              "v": 1, "ok": false, "error": "The Mac could not complete the file operation.",
              "code": "swapUnavailable",
            ])
            if op == "truncate" {
              // A refused truncate never registers a save with the Android provider.
              try guest.reply(#"{"v":1,"op":"close","handle":"\#(handle)","confirm":true}"#)
              try guest.expectRequest(["v": 1, "ok": true])
            } else if op == "sync" {
              try guest.reply(#"{"v":1,"op":"abandon","handle":"\#(handle)"}"#)
              try guest.expectRequest(["v": 1, "ok": true])
            }
            try guest.reply(#"{"v":1,"op":"list","id":"\#(root.id)"}"#)
            _ = try guest.fileID(name: "notes.txt", size: 3)
            try guest.expectRequest(["v": 1, "ok": true, "done": true])
          },
          test: { client in
            await expectError(GuestError.transport(ECONNRESET)) {
              try await client.shareFolder(
                open: { _ in
                  try FolderAccess(folder: selected, supportsSwap: op != "truncate") { _, _, _ in
                    errno = ENOTSUP
                    return false
                  }
                },
                onSaveWarning: { warning in warnings.withLock { $0.append(warning) } }
              ) {}
            }
          })
        let received = warnings.withLock { $0 }
        #expect(received.count == 1)
        let warning = try #require(received.first)
        #expect(warning.file == file)
        #expect(warning.recoveryURL == nil)
        #expect(warning.message.contains(file.path))
        #expect(warning.message.contains("under a new name"))
        #expect(try Data(contentsOf: file) == Data("old".utf8))
      }
    }

    @Test(arguments: ["sync", "close"], [false, true])
    func aConflictingMacSaveWarnsEvenIfTheErrorReplyFails(op: String, stop: Bool) async throws {
      try await withTemporaryFolder { folder in
        let selected = try selectedFolder(folder)
        let file = selected.appending(path: "notes.txt")
        try Data("old".utf8).write(to: file)
        let warnings = Mutex<[GuestClient.SaveWarning]>([])
        try await withGuest(
          script: { guest in
            guard let root = try guest.folderFrame().root else {
              throw GuestPeerError("Expected a folder attachment.")
            }
            _ = try guest.replaceNote(root.id, op: op)
            if stop {
              try guest.waitForClose()
              return
            }
            try guest.expectRequest([
              "v": 1, "ok": false, "error": "The Mac could not complete the file operation.",
            ])
            try guest.reply(#"{"v":1,"op":"list","id":"\#(root.id)"}"#)
            _ = try guest.fileID(name: "notes.txt", size: 3)
            try guest.expectRequest(["v": 1, "ok": true, "done": true])
          },
          test: { client in
            let end: any Error = stop ? CancellationError() : GuestError.transport(ECONNRESET)
            await expectError(end) {
              try await client.shareFolder(
                open: { socket in
                  try FolderAccess(folder: selected) { source, directory, name in
                    do {
                      try Data("Mac edit".utf8).write(to: file, options: .atomic)
                    } catch {
                      Issue.record(error)
                    }
                    let saved = FolderAccess.swapFiles(source, directory, name)
                    if stop { socket.cancel() }
                    return saved
                  }
                },
                onSaveWarning: { warning in warnings.withLock { $0.append(warning) } }
              ) {}
            }
          })
        let received = warnings.withLock { $0 }
        #expect(received.count == 1)
        let warning = try #require(received.first)
        #expect(warning.file == file)
        #expect(warning.original == nil)
        let temporary = try #require(warning.recoveryURL)
        #expect(warning.location?.isCurrent == true)
        let other = temporary.appending(path: "notes.txt")
        defer {
          #expect(unlink(other.path) == 0)
          #expect(rmdir(temporary.path) == 0)
        }
        #expect(try Data(contentsOf: other) == Data("Mac edit".utf8))
        #expect(try Data(contentsOf: file) == Data("new".utf8))
      }
    }

    enum Interruption: CaseIterable {
      case unread, disconnected, edited, stopped, silent
      case wrongReceipt, wrongVersion, anotherRequest, malformed
    }

    @Test(arguments: ["sync", "close"], Interruption.allCases)
    func anUnconfirmedSaveLeavesBothVersions(op: String, loss: Interruption) async throws {
      try await withTemporaryFolder { folder in
        let deadline = ManualDeadline()
        let selected = try selectedFolder(folder)
        let file = selected.appending(path: "notes.txt")
        try Data("old".utf8).write(to: file)
        let (events, ready) = AsyncStream.makeStream(of: Bool.self)
        try await withGuest(
          script: { guest in
            defer { ready.finish() }
            guard let root = try guest.folderFrame().root else {
              throw GuestPeerError("Expected a folder attachment.")
            }
            let editor = loss == .edited ? try FileHandle(forWritingTo: file) : nil
            _ = try guest.replaceNote(root.id, op: op)
            if loss == .unread {
              _ = try guest.read(4)  // Close with the body still in the socket.
              return
            }
            let receipt = try guest.saveReceipt()
            switch loss {
            case .disconnected, .unread: return
            case .edited:
              try editor?.seekToEnd()
              try editor?.write(contentsOf: Data(" edited".utf8))
              try editor?.close()
              return
            case .wrongReceipt: try guest.reply(#"{"v":1,"receipt":"another save"}"#)
            case .wrongVersion: try guest.reply(#"{"v":2,"receipt":"\#(receipt)"}"#)
            case .anotherRequest: try guest.reply(#"{"v":1,"op":"list","receipt":"\#(receipt)"}"#)
            case .malformed: try guest.reply("{")
            case .stopped: ready.yield(true)
            case .silent: deadline.fire()  // Stay connected without returning the receipt.
            }
            try guest.waitForClose()
          },
          test: { client in
            let share = Task {
              try await QueueDeadline.$schedule.withValue(deadline.schedule) {
                try await client.shareFolder(selected) {}
              }
            }
            defer { share.cancel() }
            let result = try await bounded {
              if loss == .stopped {
                try #require(await events.first { _ in true } == true)
                share.cancel()
              }
              return await share.result
            }
            let warning = try #require(
              #expect(throws: GuestClient.UnconfirmedSave.self) { try result.get() })
            #expect(deadline.limit == GuestLimits.reply)
            let previous = try #require(warning.original)
            #expect(warning.warning.location?.isCurrent == true)
            defer {
              #expect(unlink(previous.path) == 0)
              #expect(rmdir(previous.deletingLastPathComponent().path) == 0)
            }
            #expect(warning.file == file)
            #expect(warning.localizedDescription.contains(previous.path))
            #expect(warning.localizedDescription.contains(file.path))
            #expect(previous.lastPathComponent == file.lastPathComponent)
            #expect(warning.localizedDescription.contains("later edits") == (loss == .edited))
            #expect(try Data(contentsOf: file) == Data("new".utf8))
            let expected = Data((loss == .edited ? "old edited" : "old").utf8)
            #expect(try Data(contentsOf: previous) == expected)
            let next = try FolderAccess(folder: selected)
            #expect(try next.list(next.root.id).map(\.name) == ["notes.txt"])
            try Data("later Mac edit".utf8).write(to: file)
            #expect(try Data(contentsOf: previous) == expected)
          })
      }
    }

    @Test func aSecondWriterIsToldThatTheFileIsBusyAndAbandonKeepsTheOriginal() async throws {
      try await withTemporaryFolder { folder in
        let file = folder.appending(path: "notes.txt")
        let contents = Data("years of notes".utf8)
        try contents.write(to: file)
        try await withFolder(folder) { guest, root in
          let failure = "The Mac could not complete the file operation."
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
          let id = try guest.fileID(name: "notes.txt", size: contents.count)
          try guest.expectRequest(["v": 1, "ok": true, "done": true])
          let handle = try guest.openFile(id, mode: "wt", op: "prepare")
          try guest.reply(#"{"v":1,"op":"truncate","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
          try guest.writeFile(Data("new".utf8), to: handle)
          try guest.expectRequest(["v": 1, "ok": true, "size": 3])

          try guest.reply(#"{"v":1,"op":"open","id":"\#(id)","mode":"rw"}"#)
          try guest.expectRequest(["v": 1, "ok": false, "error": failure, "code": "busy"])
          try guest.reply(#"{"v":1,"op":"abandon","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
          // Any other error has no code, and the share goes on.
          try guest.reply(#"{"v":1,"op":"abandon","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": false, "error": failure])
          let editor = try guest.openFile(id, mode: "rw")
          try guest.reply(#"{"v":1,"op":"close","handle":"\#(editor)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
        }
        #expect(try Data(contentsOf: file) == contents)
      }
    }

    @Test func createsAndWritesAFileInTheSelectedFolder() async throws {
      try await withTemporaryFolder { folder in
        let contents = Data([0xff, 0, 0x41, 0x0a])
        try await withFolder(folder) { guest, root in
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.reply(
            #"{"v":1,"op":"create","parent":"\#(root)","name":"new.txt","directory":false}"#)
          let id = try guest.fileID(name: "new.txt", size: 0)
          let handle = try guest.openFile(id, mode: "rw")
          try guest.writeFile(contents, to: handle)
          try guest.expectRequest(["v": 1, "ok": true, "size": contents.count])
          try guest.reply(#"{"v":1,"op":"sync","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
          try guest.reply(#"{"v":1,"op":"close","handle":"\#(handle)"}"#)
          try guest.expectRequest(["v": 1, "ok": true])
        }
        #expect(try Data(contentsOf: folder.appending(path: "new.txt")) == contents)
      }
    }

    @Test func aRejectedAttachmentHidesTheGuestMessage() async throws {
      try await withTemporaryFolder { folder in
        let error = PlayerError(
          "Unlock Android and check that the guest supports sharing a folder.")
        try await withFolder(folder, expecting: error) { guest, _ in
          try guest.reply(#"{"v":1,"ok":false,"error":"Private guest detail"}"#)
          try guest.waitForClose()
        }
      }
    }

    @Test(arguments: [
      #"{"v":2,"op":"list","id":"root"}"#,
      #"{"v":1,"op":"stat"}"#,
      #"{"v":1,"op":"read","handle":"file","offset":-1,"size":1}"#,
      #"{"v":1,"op":"read","handle":"file","offset":0,"size":1048577}"#,
    ])
    func invalidCommandsEndTheSessionWithoutAReply(command: String) async throws {
      try await withTemporaryFolder { folder in
        try await withFolder(folder, expecting: GuestError.invalidReply) { guest, _ in
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.reply(command)
          try guest.waitForClose()
        }
      }
    }
  }

  func selectedFolder(_ folder: URL) throws -> URL {
    // FolderAccess rejects symlinks in the path, including the Mac's /var alias.
    guard let path = realpath(folder.path, nil) else {
      throw GuestPeerError("Could not resolve the temporary folder.")
    }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
  }

  // Sharing lasts until the peer hangs up, even after the last file closes.
  private func withFolder(
    _ folder: URL, expecting error: any Error = GuestError.transport(ECONNRESET),
    onSaveWarning: @escaping @MainActor @Sendable (GuestClient.SaveWarning) -> Void = { _ in
      Issue.record("Unexpected shared file warning.")
    },
    script: @escaping @Sendable (GuestConnection, String) throws -> Void
  ) async throws {
    let selected = try selectedFolder(folder)
    try await withGuest(
      script: { guest in
        let attachment = try guest.folderFrame()
        guard attachment.op == "folder.attach", let root = attachment.root,
          root.directory, root.name == selected.lastPathComponent, !root.id.isEmpty
        else { throw GuestPeerError("Expected the selected folder in folder.attach.") }
        try script(guest, root.id)
      },
      test: { client in
        await expectError(error) {
          try await client.shareFolder(selected, onSaveWarning: onSaveWarning) {}
        }
      })
  }

  private struct FolderFrame: Decodable {
    let v: Int
    let op: String?
    let root: FolderAccess.Entry?
    let ok: Bool?
    let entry: FolderAccess.Entry?
    let handle: String?
    let receipt: String?
  }

  private extension GuestConnection {
    func folderFrame() throws -> FolderFrame {
      let length = try read(4).reduce(0) { ($0 << 8) | Int($1) }
      let frame = try JSONDecoder().decode(FolderFrame.self, from: read(length))
      guard frame.v == 1 else { throw GuestPeerError("Unexpected folder protocol version.") }
      return frame
    }

    func fileID(name: String, size: Int) throws -> String {
      let reply = try folderFrame()
      guard reply.ok == true, let entry = reply.entry, !entry.directory,
        entry.name == name, entry.size == size, !entry.id.isEmpty
      else { throw GuestPeerError("Expected a file named \(name) with \(size) bytes.") }
      return entry.id
    }

    func openFile(_ id: String, mode: String, op: String = "open") throws -> String {
      try reply(#"{"v":1,"op":"\#(op)","id":"\#(id)","mode":"\#(mode)"}"#)
      let opened = try folderFrame()
      guard opened.ok == true, let handle = opened.handle, !handle.isEmpty else {
        throw GuestPeerError("Expected a file handle for mode \(mode).")
      }
      return handle
    }

    func replaceNote(_ root: String, op: String, confirm: Bool = true) throws -> String {
      try reply(#"{"v":1,"ok":true}"#)
      try reply(#"{"v":1,"op":"list","id":"\#(root)"}"#)
      let id = try fileID(name: "notes.txt", size: 3)
      try expectRequest(["v": 1, "ok": true, "done": true])
      let handle = try openFile(id, mode: "wt", op: "prepare")
      try reply(#"{"v":1,"op":"truncate","handle":"\#(handle)"}"#)
      if op == "truncate" { return handle }
      try expectRequest(["v": 1, "ok": true])
      try writeFile(Data("new".utf8), to: handle)
      try expectRequest(["v": 1, "ok": true, "size": 3])
      let option = confirm ? #","confirm":true"# : ""
      try reply(#"{"v":1,"op":"\#(op)","handle":"\#(handle)"\#(option)}"#)
      return handle
    }

    func saveReceipt() throws -> String {
      let frame = try folderFrame()
      guard frame.ok == true, let receipt = frame.receipt, UUID(uuidString: receipt) != nil else {
        throw GuestPeerError("Expected a receipt for the completed replacement.")
      }
      return receipt
    }

    func writeFile(_ data: Data, to handle: String) throws {
      try reply(#"{"v":1,"op":"write","handle":"\#(handle)","offset":0,"size":\#(data.count)}"#)
      try write(data)
    }
  }
#endif
