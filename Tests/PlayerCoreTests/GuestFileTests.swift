#if os(macOS)
  import Foundation
  import Synchronization
  import Testing

  @testable import PlayerCore

  @Suite("Android file transfer", .timeLimit(.minutes(1)))
  struct GuestFileTests {
    // Spans several chunks and far exceeds the socket buffers. A period of 251
    // doesn't divide the chunk size, so reordered chunks change the bytes.
    private let contents = Data((0..<(2 << 20) + 3).map { UInt8($0 % 251) })

    @Test func sendsEveryByteAndReturnsTheAssignedName() async throws {
      try await withTemporaryFolder { folder in
        let source = folder.appending(path: "report.bin")
        let contents = self.contents
        try contents.write(to: source)
        try await withGuest(
          script: { guest in
            try guest.expectRequest([
              "v": 1, "op": "file.import", "name": "report.bin", "size": contents.count,
            ])
            guard try guest.read(contents.count) == contents else {
              throw GuestPeerError("The received file differs from the source.")
            }
            try guest.reply(#"{"v":1,"ok":true,"name":"report (1).bin"}"#)
            try guest.waitForClose()
          },
          test: { client in
            let name = try await GuestFiles(socketPath: client.socketPath).send(source)
            #expect(name == "report (1).bin")
          })
      }
    }

    @Test func rejectionInterruptsABlockedUpload() async throws {
      try await withTemporaryFolder { folder in
        let source = folder.appending(path: "report.bin")
        try contents.write(to: source)
        let size = contents.count
        // Keeps the guest connected but not reading until the client has thrown.
        let thrown = DispatchSemaphore(value: 0)
        try await withGuest(
          script: { guest in
            try guest.expectRequest([
              "v": 1, "op": "file.import", "name": "report.bin", "size": size,
            ])
            try guest.reply(#"{"v":1,"ok":false,"error":"Downloads is full."}"#)
            thrown.wait()
          },
          test: { client in
            defer { thrown.signal() }
            await expectError(GuestError.rejected("Downloads is full.")) {
              _ = try await GuestFiles(socketPath: client.socketPath).send(source)
            }
          })
      }
    }

    @Test func receivesChunksUnderASafeName() async throws {
      try await withTemporaryFolder { folder in
        let contents = self.contents
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"../notes.txt"}"#)
            try guest.expectRequest(["v": 1, "op": "file.accept", "limit": 1 << 30])
            try guest.writeFrame(contents.prefix(1 << 20))
            try guest.writeFrame(contents.dropFirst(1 << 20).prefix(1 << 20))
            try guest.writeFrame(contents.dropFirst(2 << 20))
            try guest.writeFrame(Data())
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in
            let files = GuestFiles(socketPath: client.socketPath) { _ in 1 << 30 }
            let saved = try await files.receive { name in
              #expect(name == "notes.txt")
              // An unsafe name must not write outside the temporary folder.
              return name == "notes.txt" ? folder.appending(path: name) : nil
            }
            let url = try #require(saved)
            #expect(url == folder.appending(path: "notes.txt"))
            #expect(try Data(contentsOf: url) == contents)
            let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(entries == ["notes.txt"])
          })
      }
    }

    @Test func theOfferedSizeAndProgressAreReported() async throws {
      try await withTemporaryFolder { folder in
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"notes.txt","size":5}"#)
            // The guest stops at the same limit.
            try guest.expectRequest(["v": 1, "op": "file.accept", "limit": 100])
            try guest.writeFrame(Data("ab".utf8))
            try guest.writeFrame(Data("cde".utf8))
            try guest.writeFrame(Data())
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in
            let received = Mutex<[Int64]>([])
            let files = GuestFiles(socketPath: client.socketPath) { _ in 100 }
            _ = try await files.receive(
              progress: { count in received.withLock { $0.append(count) } },
              destination: { offer in
                #expect(offer.name == "notes.txt")
                #expect(offer.size == 5)
                return folder.appending(path: offer.name)
              })
            #expect(received.withLock { $0 } == [2, 5])
          })
      }
    }

    @Test func aFileThatNeverEndsStopsAtTheLimit() async throws {
      try await withTemporaryFolder { folder in
        let error = PlayerError(
          "The file is larger than the 1 MB this disk has room for. Free up space or choose another disk.")
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"endless"}"#)
            try guest.expectRequest(["v": 1, "op": "file.accept", "limit": 1_000_000])
            // An older guest ignores the limit. Stop on our own if the Mac never objects.
            for _ in 0..<64 {
              do { try guest.writeFrame(Data(count: 64 << 10)) } catch { return }
            }
            try guest.writeFrame(Data())
            try guest.reply(#"{"v":1,"ok":true}"#)
          },
          test: { client in
            let files = GuestFiles(socketPath: client.socketPath) { _ in 1_000_000 }
            await expectError(error) {
              _ = try await files.receive { _ in folder.appending(path: "endless") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    @Test func aFileThatCannotFitIsRefusedBeforeItIsSent() async throws {
      try await withTemporaryFolder { folder in
        let error = PlayerError(
          "The file is larger than the 1 MB this disk has room for. Free up space or choose another disk.")
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"film.mkv","size":1000001}"#)
            try guest.waitForClose()
          },
          test: { client in
            let files = GuestFiles(socketPath: client.socketPath) { _ in 1_000_000 }
            await expectError(error) {
              _ = try await files.receive { _ in folder.appending(path: "film.mkv") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    @Test func theDiskLimitLeavesRoomForTheMac() {
      let gib: Int64 = 1 << 30
      #expect(GuestLimits.receivedBytes(free: 100 * gib) == 98 * gib)
      #expect(GuestLimits.receivedBytes(free: 1 * gib) == gib / 2)
      #expect(GuestLimits.receivedBytes(free: 0) == 0)
    }

    @Test func guestCancellationNeverAsksForADestination() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "file.export"])
          try guest.reply(#"{"v":1,"ok":true,"cancelled":true}"#)
          try guest.waitForClose()
        },
        test: { client in
          let saved = try await GuestFiles(socketPath: client.socketPath).receive { _ in
            Issue.record("A cancelled export asked for a destination.")
            return nil
          }
          #expect(saved == nil)
        })
    }
  }
#endif
