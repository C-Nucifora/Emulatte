#if os(macOS)
  import EngineClient
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Android app drops", .timeLimit(.minutes(1)))
  struct GuestOfferTests {
    private func withDisplay(
      _ id: @escaping @Sendable () -> Int,
      script: @escaping @Sendable (GuestConnection) throws -> Void,
      test: (GuestClient) async throws -> Void
    ) async throws {
      try await withTemporaryFolder { folder in
        let requests = Mutex(0)
        try await withGuest(
          in: folder, connections: 2,
          script: { guest in
            let number = requests.withLock {
              $0 += 1
              return $0
            }
            guard number == 1 else { return try script(guest) }
            try guest.expectRequest(["v": 1, "op": "displays"])
            try guest.reply("""
              {"v":1,"ok":true,"displays":[
                {"port":4,"id":19,"width":100,"height":200},
                {"port":3,"id":\(id()),"width":100,"height":200}
              ]}
              """)
          }, test: test)
      }
    }

    @Test func offersTheAssignedNamesAfterADisplayReconnect() async throws {
      try await withTemporaryFolder { folder in
        let source = folder.appending(path: "note.txt")
        try Data("abc".utf8).write(to: source)
        try await withGuest(
          script: { guest in
            try guest.expectRequest([
              "v": 1, "op": "file.import", "name": "note.txt", "size": 3,
            ])
            guard try guest.read(3) == Data("abc".utf8) else { throw GuestPeerError("Bad file") }
            try guest.reply(#"{"v":1,"ok":true,"name":"note (1).txt"}"#)
          },
          test: { importer in
            let display = Mutex(17)
            try await withDisplay(
              { display.withLock { $0 } },
              script: { guest in
                try guest.expectRequest([
                  "v": 1, "op": "content.offer", "package": "com.example.notes",
                  "display": 35, "files": ["note (1).txt", "second.txt"],
                ])
                try guest.reply(#"{"v":1,"ok":true}"#)
              },
              test: { client in
                let updates = Mutex<[Int]>([])
                let session = GuestOfferSession(guest: client)
                let other = folder.appending(path: "second.txt")
                try Data().write(to: other)
                try await session.send(
                  .files([source, other]), package: "com.example.notes", port: 3,
                  progress: { index, _ in updates.withLock { $0.append(index) } },
                  importFile: { url in
                    if url == other {
                      // Port 3 reconnected while Android was saving the second file.
                      display.withLock { $0 = 35 }
                      return "second.txt"
                    }
                    return try await GuestFiles(route: importer.route).send(url)
                  })
                #expect(updates.withLock { $0 } == [1, 2])
              })
          })
      }
    }

    @Test(arguments: ["success", "unsupported", "locked", "error"])
    func offersTextAndDistinguishesRejections(code: String) async throws {
      try await withDisplay(
        { 9 }, script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "content.offer", "package": "com.example.notes",
            "display": 9, "text": "café",
          ])
          if code == "success" {
            try guest.reply(#"{"v":1,"ok":true}"#)
          } else if code == "error" {
            try guest.reply(#"{"v":1,"ok":false,"error":"App is gone."}"#)
          } else {
            try guest.reply(#"{"v":1,"ok":false,"code":"\#(code)","error":"declined"}"#)
          }
        },
        test: { client in
          let session = GuestOfferSession(guest: client)
          func offer() async throws {
            try await session.send(.text("café"), package: "com.example.notes", port: 3)
          }
          switch code {
          case "success": try await offer()
          case "unsupported": await expectError(GuestOfferError.unsupported, from: offer)
          case "locked": await expectError(GuestError.locked, from: offer)
          default: await expectError(GuestError.rejected("App is gone."), from: offer)
          }
          #expect(await session.isSupported)
        })
    }

    @Test func unknownOperationStopsFurtherImports() async throws {
      var saved: GuestOfferSession?
      try await withDisplay(
        { 3 }, script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "content.offer", "package": "com.example.notes",
            "display": 3, "text": "test",
          ])
          try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          let session = GuestOfferSession(guest: client)
          saved = session
          try await session.send(.text("test"), package: "com.example.notes", port: 3)
          #expect(await session.isSupported == false)
        })
      try await saved?.send(.files([]), package: "com.example.notes", port: 3)
    }

    @Test func rejectsTheWholeBatchBeforeImportingAFolder() async throws {
      try await withTemporaryFolder { folder in
        let file = folder.appending(path: "note.txt")
        try Data().write(to: file)
        #expect(throws: PlayerError.self) { try GuestOffer.validate([file, folder]) }
      }
    }

    @Test(arguments: [false, true])
    func aFailedDropNamesTheFileAndCountsOnlyConfirmedImports(missing: Bool) async throws {
      try await withTemporaryFolder { folder in
        let urls = ["one.txt", "two.txt", "three.txt"].map { folder.appending(path: $0) }
        for url in urls { try Data(url.lastPathComponent.utf8).write(to: url) }
        let (one, other) = try OwnedDescriptor.socketPair()
        let calls = Mutex<[String]>([])
        let manager = LauncherConnection(
          one,
          onRequest: { request, reply in
            let call: String
            switch request {
            case .importFile: call = "import"
            case .cancelDrop: call = "cancel"
            case .deliver(text: nil): call = "deliver"
            default: return reply(.refused(.failed))
            }
            let number = calls.withLock {
              $0.append(call)
              return $0.count
            }
            reply(call == "import" && number == 2 ? .refused(.failed) : .done)
          }, onEnd: { _ in })
        defer { manager.close() }
        let link = ManagerLink(other) { _ in }
        defer { link.close() }
        let session = GuestOfferSession(guest: GuestClient(runtime: folder), link: link)
        let reason = missing
          ? "Emulatte couldn’t find “\u{2068}two.txt\u{2069}” on this Mac."
          : "Emulatte couldn’t verify the copy of “\u{2068}two.txt\u{2069}”."
        await expectError(PlayerError(reason + " Android confirmed saving 1 of 3 files.")) {
          try await bounded {
            try await session.send(.files(urls), package: "com.example.notes", port: 3) { index, _ in
              // Remove it after validation and the first confirmation.
              if missing && index == 2 { try? FileManager.default.removeItem(at: urls[1]) }
            }
          }
        }
        // The next drop must start after the manager has discarded the first one.
        try await bounded {
          try await session.send(.files([urls[2]]), package: "com.example.notes", port: 3)
        }
        let before = missing ? ["import"] : ["import", "import"]
        #expect(calls.withLock { $0 } == before + ["cancel", "import", "deliver"])
      }
    }

    @Test(arguments: [false, true])
    func anInterruptedImportDoesNotPromiseAllFilesAreInDownloads(locked: Bool) async throws {
      try await withTemporaryFolder { folder in
        let first = folder.appending(path: "one.txt")
        let second = folder.appending(path: "two\n\u{202E}new.txt")
        for file in [first, second] { try Data().write(to: file) }
        let session = GuestOfferSession(guest: GuestClient(runtime: folder))
        let name = "“\u{2068}two new.txt\u{2069}”"
        let reason = locked
          ? "Unlock Android System to copy \(name)."
          : "Emulatte couldn’t copy \(name). The file ended before its declared size."
        await expectError(PlayerError(reason + " Android confirmed saving 1 of 2 files.")) {
          try await session.send(
            .files([first, second]), package: "com.example.notes", port: 3,
            progress: { _, _ in },
            importFile: { url in
              if url == first { return "one.txt" }
              if locked { throw GuestError.locked }
              throw PlayerError("The file ended before its declared size.")
            })
        }
      }
    }

    @Test(arguments: [false, true])
    func aLostConnectionPreservesTheCauseAndConfirmedCount(engine: Bool) async throws {
      try await withTemporaryFolder { folder in
        let files = ["one.txt", "two.txt", "three.txt"].map { folder.appending(path: $0) }
        for url in files { try Data().write(to: url) }
        let session = GuestOfferSession(guest: GuestClient(runtime: folder))
        let imported = Mutex<[URL]>([])
        do {
          try await session.send(
            .files(files), package: "com.example.notes", port: 3, progress: { _, _ in },
            importFile: { url in
              imported.withLock { $0.append(url) }
              if url == files[0] { return "one.txt" }
              if engine { throw EngineError.noReply(command: "import") }
              throw GuestError.unavailable
            })
          Issue.record("The drop finished after losing the connection.")
        } catch let error as GuestOfferSession.InterruptedCopy {
          let reason = "Emulatte couldn’t verify the copy of “\u{2068}two.txt\u{2069}”."
          #expect(error.message == reason + " Android confirmed saving 1 of 3 files.")
          if engine {
            #expect(error.cause as? EngineError == .noReply(command: "import"))
          } else {
            guard case GuestError.unavailable = error.cause else {
              Issue.record("The guest error was lost.")
              return
            }
          }
        }
        #expect(imported.withLock { $0 } == Array(files.prefix(2)))
        #expect(await session.isSupported)
      }
    }

    @Test func cancellingMidImportClosesTheSocketAndSkipsTheOffer() async throws {
      try await withTemporaryFolder { folder in
        let file = folder.appending(path: "video.bin")
        let size = 8 << 20
        try Data(count: size).write(to: file)
        let sending = Mutex<Task<Void, any Error>?>(nil)
        try await withGuest(
          script: { guest in
            try guest.expectRequest([
              "v": 1, "op": "file.import", "name": "video.bin", "size": size,
            ])
            _ = try guest.read(1)
            // Cancel before the guest reads another byte, without blocking its thread.
            guard let task = sending.withLock({ $0 }) else { throw GuestPeerError("No import.") }
            task.cancel()
            do {
              _ = try guest.read(size - 1)
              throw GuestPeerError("The import finished despite cancellation.")
            } catch let error as GuestPeerError where error.description.hasPrefix("The client closed") {
              return
            }
          },
          test: { client in
            let task = sending.withLock { pending in
              let task = Task {
                try await GuestOfferSession(guest: client).send(
                  .files([file]), package: "com.example.video", port: 3)
              }
              pending = task
              return task
            }
            defer { task.cancel() }
            let result = try await bounded { await task.result }
            #expect(throws: CancellationError.self) { try result.get() }
          })
      }
    }
  }
#endif
