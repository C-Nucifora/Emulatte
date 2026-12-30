#if os(macOS)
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
