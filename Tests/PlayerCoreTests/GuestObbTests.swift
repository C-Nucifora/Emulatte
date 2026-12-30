#if os(macOS)
  import Foundation
  import Synchronization
  import Testing

  @testable import PlayerCore

  @Suite("Guest expansion files", .timeLimit(.minutes(1)))
  struct GuestObbTests {
    @Test func listsAndRemovesAnExpansion() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "obb.list", "package": "org.example.game"])
          try guest.reply(
            #"{"v":1,"ok":true,"files":[{"name":"main.obb","size":5368709120}]}"#)
        },
        test: { client in
          let files = try await client.listObb(package: "org.example.game")
          #expect(files == [GuestObbFile(name: "main.obb", size: 5_368_709_120, allocated: nil)])
        })
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "obb.remove", "package": "org.example.game", "name": "main.obb",
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          try await client.removeObb(package: "org.example.game", name: "main.obb")
        })
    }

    @Test func reportsLockedExpansionFiles() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "obb.list", "package": "org.example.game"])
          try guest.reply(#"{"v":1,"ok":false,"code":"locked","error":"Unlock Android"}"#)
        },
        test: { client in
          await expectError(GuestError.locked) {
            _ = try await client.listObb(package: "org.example.game")
          }
        })
    }

    @Test func streamsRawChunksAndReportsBytesSent() async throws {
      let counts = Mutex<[UInt64]>([])
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "obb.import", "package": "org.example.game",
            "name": "main.obb", "size": 5,
          ])
          guard try guest.read(5) == Data([0, 255, 2, 3, 4]) else {
            throw GuestPeerError("Expansion bytes changed.")
          }
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.waitForClose()
        },
        test: { client in
          try await client.importObb(
            package: "org.example.game", name: "main.obb", size: 5,
            progress: { count in counts.withLock { $0.append(count) } }
          ) { write in
            try write(Data([0, 255]))
            try write(Data([2, 3, 4]))
          }
          #expect(counts.withLock { $0 } == [2, 5])
        })
    }

    @Test func holdsTheLastChunkUntilValidationFinishes() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "obb.import", "package": "org.example.game",
            "name": "main.obb", "size": 3,
          ])
          try guest.waitForClose()
        },
        test: { client in
          await expectError(PlayerError("Bad checksum")) {
            try await client.importObb(package: "org.example.game", name: "main.obb", size: 3) {
              try $0(Data([1, 2, 3]))
              throw PlayerError("Bad checksum")
            }
          }
        })
    }

    @Test func reportsAnEarlyRejectionDuringALargeUpload() async throws {
      let finished = DispatchSemaphore(value: 0)
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "obb.import", "package": "org.example.game",
            "name": "main.obb", "size": 5_368_709_120,
          ])
          try guest.reply(#"{"v":1,"ok":false,"error":"No space"}"#)
          finished.wait()
        },
        test: { client in
          defer { finished.signal() }
          await expectError(GuestError.rejected("No space")) {
            try await client.importObb(
              package: "org.example.game", name: "main.obb", size: 5_368_709_120
            ) { write in
              let chunk = Data(repeating: 1, count: 1 << 20)
              for _ in 0..<5120 { try write(chunk) }
            }
          }
        })
    }
  }
#endif
