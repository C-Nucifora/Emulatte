#if os(macOS)
  import Foundation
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
            try guest.expectRequest(["v": 1, "op": "file.accept"])
            try guest.writeFrame(contents.prefix(1 << 20))
            try guest.writeFrame(contents.dropFirst(1 << 20).prefix(1 << 20))
            try guest.writeFrame(contents.dropFirst(2 << 20))
            try guest.writeFrame(Data())
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in
            let saved = try await GuestFiles(socketPath: client.socketPath).receive { name in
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
