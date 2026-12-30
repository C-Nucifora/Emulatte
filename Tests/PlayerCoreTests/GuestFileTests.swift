#if os(macOS)
  import EngineClient
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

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
            let name = try await GuestFiles(route: client.route).send(source)
            #expect(name == "report (1).bin")
          })
      }
    }

    /// The library sends a file by its path. A drop onto an app's window goes to the
    /// manager as an open file.
    enum Way: CaseIterable { case library, window }

    private func drop(_ source: URL, for client: GuestClient) async throws {
      let (one, other) = try OwnedDescriptor.socketPair()
      let manager = LauncherConnection(
        one,
        onRequest: { request, reply in
          guard case .importFile(let file) = request else { return reply(.refused(.failed)) }
          Task {
            do {
              _ = try await GuestFiles(route: client.route).send(file)
              reply(.done)
            } catch { reply(.refused(.failed)) }
          }
        }, onEnd: { _ in })
      defer { manager.close() }
      let window = ManagerLink(other) { _ in }
      defer { window.close() }
      guard case .done = try await window.ask(.importFile(try GuestFiles.open(source))) else {
        throw GuestPeerError("The manager refused the file.")
      }
    }

    /// Sends an empty file and returns the time that the guest got with it.
    private func sentTime(
      _ name: String, _ attributes: [FileAttributeKey: Any], _ way: Way
    ) async throws -> Int64? {
      let time = Mutex<Int64?>(nil)
      try await withTemporaryFolder { folder in
        let source = folder.appending(path: name)
        try Data().write(to: source)
        try FileManager.default.setAttributes(attributes, ofItemAtPath: source.path)
        try await withGuest(
          script: { guest in
            let request = try guest.request()
            guard request["op"] as? String == "file.import", request["name"] as? String == name
            else { throw GuestPeerError("Unexpected request: \(request)") }
            // A null would be a value too, and Android refuses 1.5 and true.
            if let modified = request["modified"] {
              guard let number = modified as? NSNumber,
                CFGetTypeID(number) == CFNumberGetTypeID(), !CFNumberIsFloatType(number)
              else { throw GuestPeerError("The time is not a whole number: \(request)") }
              time.withLock { $0 = number.int64Value }
            }
            try guest.reply(#"{"v":1,"ok":true,"name":"file"}"#)
          },
          test: { client in
            switch way {
            case .library: _ = try await GuestFiles(route: client.route).send(source)
            case .window: try await drop(source, for: client)
            }
          })
      }
      return time.withLock { $0 }
    }

    private static let old = Date(timeIntervalSince1970: 1_609_556_645)

    @Test(arguments: [
      "photo.jpg", "PHOTO.JPG", "photo.heic", "screen.png", "clip.mov", "clip.mp4",
    ], Way.allCases)
    func photosAndVideosKeepTheirTime(_ name: String, _ way: Way) async throws {
      #expect(try await sentTime(name, [.modificationDate: Self.old], way) == 1_609_556_645_000)
    }

    /// Or Android would hide an old one from Recents right after it arrived.
    @Test(arguments: ["paper.pdf", "notes.txt", "song.mp3", "backup.zip", "unknown", "photo.jpg.txt"], Way.allCases)
    func otherFilesArriveWithoutATime(_ name: String, _ way: Way) async throws {
      #expect(try await sentTime(name, [.modificationDate: Self.old], way) == nil)
    }

    /// macOS also knows types that are not in the name.
    @Test(arguments: Way.allCases)
    func theTypeIsNotOnlyTheExtension(_ way: Way) async throws {
      let jpeg = NSNumber(value: UInt32(0x4A50_4547))  // "JPEG"
      let time = try await sentTime("photo", [.modificationDate: Self.old, .hfsTypeCode: jpeg], way)
      #expect(time == 1_609_556_645_000)
    }

    @Test(arguments: [
      Date.now + 86_400, Date(timeIntervalSince1970: -86_400), Date(timeIntervalSince1970: 0),
    ], Way.allCases)
    func aPhotoWithoutAUsableTimeArrivesWithoutOne(_ date: Date, _ way: Way) async throws {
      #expect(try await sentTime("photo.jpg", [.modificationDate: date], way) == nil)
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
              _ = try await GuestFiles(route: client.route).send(source)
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
            let files = GuestFiles(route: client.route) { _ in 1 << 30 }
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

    @Test func pickerNamesKeepTheirSpellingAndEmoji() async throws {
      let england = "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}"
      let name = "Cafe\u{301} (50% #1) + می\u{200C}خواهم 👩🏽‍💻 \(england).txt"
      for (offered, expected) in [
        (name, name),
        ("\u{200D}.\u{200C}", "Android File"),
        ("\u{202E}notes\u{E0067}\u{E007F}.txt", "notes.txt"),
        ("\u{1F3F4}\u{E0067}.txt", "\u{1F3F4}.txt"),
      ] {
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            let offer: [String: Any] = ["v": 1, "ok": true, "name": offered]
            try guest.writeFrame(JSONSerialization.data(withJSONObject: offer))
            try guest.waitForClose()
          },
          test: { client in
            let suggestion = Mutex<String?>(nil)
            let saved = try await GuestFiles(route: client.route).receive { name in
              suggestion.withLock { $0 = name }
              return nil
            }
            let actual = try #require(suggestion.withLock { $0 })
            #expect(actual.unicodeScalars.elementsEqual(expected.unicodeScalars))
            #expect(saved == nil)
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
            let files = GuestFiles(route: client.route) { _ in 100 }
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
            let files = GuestFiles(route: client.route) { _ in 1_000_000 }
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
            let files = GuestFiles(route: client.route) { _ in 1_000_000 }
            await expectError(error) {
              _ = try await files.receive { _ in folder.appending(path: "film.mkv") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    @Test func unknownFreeSpaceAllowsTheOfferedSize() async throws {
      try await withTemporaryFolder { folder in
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"notes.txt","size":5}"#)
            try guest.expectRequest(["v": 1, "op": "file.accept"])
            try guest.writeFrame(Data("abcde".utf8))
            try guest.writeFrame(Data())
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in
            let files = GuestFiles(route: client.route) { _ in nil }
            _ = try await files.receive { folder.appending(path: $0) }
          })
        #expect(try Data(contentsOf: folder.appending(path: "notes.txt")) == Data("abcde".utf8))
      }
    }

    @Test func unknownFreeSpaceStopsAFileLargerThanOffered() async throws {
      try await withTemporaryFolder { folder in
        let error = PlayerError(
          "The file is larger than Android reported. Emulatte couldn’t check the available space here. Choose another location.")
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"endless","size":5}"#)
            try guest.expectRequest(["v": 1, "op": "file.accept"])
            try guest.writeFrame(Data("abcde".utf8))
            try guest.writeFrame(Data("f".utf8))
            try guest.waitForClose()
          },
          test: { client in
            let files = GuestFiles(route: client.route) { _ in nil }
            await expectError(error) {
              _ = try await files.receive { _ in folder.appending(path: "endless") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    @Test func unknownFreeSpaceAndSizeAreRefusedBeforeAnythingIsSent() async throws {
      try await withTemporaryFolder { folder in
        let error = PlayerError(
          "Emulatte couldn’t check the available space here. Android didn’t report the file size. Choose another location.")
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"endless"}"#)
            try guest.waitForClose()
          },
          test: { client in
            let files = GuestFiles(route: client.route) { _ in nil }
            await expectError(error) {
              _ = try await files.receive { _ in folder.appending(path: "endless") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    enum Step: CaseIterable { case write, close, publish }

    /// The limit passes, and then the disk turns out to be full. Nothing real is filled.
    @Test(arguments: Step.allCases, [ENOSPC, EDQUOT])
    func aFullDiskHasItsOwnMessageAndKeepsNothing(step: Step, code: Int32) async throws {
      let full = POSIXError(try #require(POSIXErrorCode(rawValue: code)))
      var calls = GuestFiles.FileCalls()
      switch step {
      case .write: calls.write = { _, _ in throw full }
      case .close:
        calls.close = {
          try $0.close()
          throw full
        }
      case .publish: calls.publish = { _, _ in code }
      }
      try await withTemporaryFolder { folder in
        try await withGuest(
          script: sendsAFile,
          test: { [calls] client in
            let files = GuestFiles(route: client.route, calls: calls) { _ in 1 << 30 }
            await expectError(
              PlayerError(
                "There isn’t enough space available on this disk. Free up space or choose another disk, then try again.")
            ) {
              _ = try await files.receive { _ in folder.appending(path: "notes.txt") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    @Test func aPartialFileThatCannotBeDeletedIsReported() async throws {
      var calls = GuestFiles.FileCalls()
      calls.write = { _, _ in throw POSIXError(.ENOSPC) }
      calls.remove = { _ in EACCES }
      try await withTemporaryFolder { folder in
        try await withGuest(
          script: sendsAFile,
          test: { [calls] client in
            let files = GuestFiles(route: client.route, calls: calls) { _ in 1 << 30 }
            let error = await #expect(throws: GuestFiles.UnfinishedFile.self) {
              _ = try await files.receive { _ in folder.appending(path: "notes.txt") }
            }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            let unfinished = try #require(error)
            #expect(left == [unfinished.file.lastPathComponent])
            let text = unfinished.localizedDescription
            #expect(text.hasPrefix("There isn’t enough space available on this disk."))
            #expect(text.contains("open “\(folder.path)” and look for “\(left[0])”"))
          })
      }
    }

    /// Another program can delete the partial file first. Then nothing is left to report.
    @Test func aPartialFileThatIsAlreadyGoneKeepsTheOriginalError() async throws {
      var calls = GuestFiles.FileCalls()
      calls.publish = { from, _ in
        unlink(from)
        return ENOENT
      }
      try await withTemporaryFolder { folder in
        try await withGuest(
          script: sendsAFile,
          test: { [calls] client in
            let files = GuestFiles(route: client.route, calls: calls) { _ in 1 << 30 }
            await expectError(POSIXError(.ENOENT)) {
              _ = try await files.receive { _ in folder.appending(path: "notes.txt") }
            }
          })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      }
    }

    /// Cancels once the first chunk is on the disk and Android has more to send.
    @Test(arguments: [true, false])
    func cancellingAHalfSentFileAccountsForIt(deletes: Bool) async throws {
      var calls = GuestFiles.FileCalls()
      if !deletes { calls.remove = { _ in EACCES } }
      try await withTemporaryFolder { folder in
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "file.export"])
            try guest.reply(#"{"v":1,"ok":true,"name":"notes.txt"}"#)
            try guest.expectRequest(["v": 1, "op": "file.accept", "limit": 1 << 30])
            try guest.writeFrame(Data("abc".utf8))
            try guest.waitForClose()
          },
          test: { [calls] client in
            let files = GuestFiles(route: client.route, calls: calls) { _ in 1 << 30 }
            let (counts, received) = AsyncStream.makeStream(of: Int64.self)
            let transfer = Task {
              // Ends the wait below if the transfer fails before any progress.
              defer { received.finish() }
              return try await files.receive(
                progress: { received.yield($0) },
                destination: { _ in folder.appending(path: "notes.txt") })
            }
            defer { transfer.cancel() }
            let result = try await bounded {
              try #require(await counts.first { _ in true } == 3)
              transfer.cancel()
              return await transfer.result
            }
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(throws: (any Error).self) { try result.get() }
            guard case .failure(let error) = result else { return }
            if deletes {
              #expect(error is CancellationError)
              #expect(left.isEmpty)
            } else {
              let unfinished = try #require(error as? GuestFiles.UnfinishedFile)
              #expect(unfinished.cause is CancellationError)
              #expect(left == [unfinished.file.lastPathComponent])
              #expect(unfinished.localizedDescription.hasPrefix("In the Finder, open"))
            }
          })
      }
    }

    private let sendsAFile: @Sendable (GuestConnection) throws -> Void = { guest in
      try guest.expectRequest(["v": 1, "op": "file.export"])
      try guest.reply(#"{"v":1,"ok":true,"name":"notes.txt"}"#)
      try guest.expectRequest(["v": 1, "op": "file.accept", "limit": 1 << 30])
      // The client can hang up as soon as a write fails.
      do {
        try guest.writeFrame(Data("abc".utf8))
        try guest.writeFrame(Data())
        try guest.reply(#"{"v":1,"ok":true}"#)
      } catch {}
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
          let saved = try await GuestFiles(route: client.route).receive { _ in
            Issue.record("A cancelled export asked for a destination.")
            return nil
          }
          #expect(saved == nil)
        })
    }
  }
#endif
