#if os(macOS)
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Clipboard sync", .timeLimit(.minutes(1)))
  struct GuestClipboardTests {
    @Test func receivesNewClipsInOrderAndDoesNotSendThemBack() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.watch"])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"changed","seq":1,"text":"Café"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"changed","seq":2,"text":"Café"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"disconnected"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let events = Mutex<[GuestClipboardEvent]>([])
          let session = GuestClipboardSession(guest: client)
          try await session.watch { event in events.withLock { $0.append(event) } }
          let received = events.withLock { $0 }
          #expect(received == [
            .ready, .changed(seq: 1, text: "Café"), .changed(seq: 2, text: "Café"), .disconnected,
          ])
          var changes = GuestClipboardChanges()
          for case .changed(let seq, _) in received {
            let ownWrite = 25 + seq
            changes.reset(to: ownWrite)
            let echoed = changes.shouldRead(ownWrite)
            #expect(!echoed)
          }
          // Copying the same string again is a new change.
          let newCopy = changes.shouldRead(28)
          let sameCount = changes.shouldRead(28)
          #expect(newCopy)
          #expect(!sameCount)
        })
    }

    @Test func macWriteUsesSensitiveSetAndWaitsForANewAndroidClip() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.watch"])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          // Android skips the sensitive clipboard.set without consuming seq 1.
          try guest.reply(#"{"v":1,"ok":true,"event":"changed","seq":1,"text":"Android"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"disconnected"}"#)
        },
        test: { client in
          let session = GuestClipboardSession(guest: client)
          let delivered = Mutex<[String]>([])
          try await withGuest(
            script: { guest in
              try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": "Mac"])
              try guest.reply(#"{"v":1,"ok":true}"#)
            },
            test: { writer in
              try await session.watch { event in
                if case .ready = event {
                  do { try await writer.setClipboardText("Mac") } catch { Issue.record(error) }
                }
                if case .changed(_, let text) = event { delivered.withLock { $0.append(text) } }
              }
            })
          #expect(delivered.withLock { $0 } == ["Android"])
        })
    }

    @Test func aManualCopyRechecksThePasteboardAfterConnecting() async throws {
      let connected = Mutex(false)
      let changed = PlayerError("The clip changed.")
      try await withGuest(
        handshake: "",
        script: { guest in
          connected.withLock { $0 = true }
          try guest.write(Data("OK 1024\n".utf8))
          try guest.waitForClose()
        },
        test: { client in
          await expectError(changed) {
            try await client.setClipboardText("A") {
              if connected.withLock({ $0 }) { throw changed }
            }
          }
        })
    }

    @Test func aCancelledCopyDoesNotWaitForTheEarlierReply() async throws {
      let (held, hold) = AsyncStream.makeStream(of: GuestConnection.self)
      defer { hold.finish() }
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": "A"])
          hold.yield(guest)
        },
        test: { client in
          try await bounded { @MainActor in
            let first = Task { try await client.setClipboardText("A") }
            defer { first.cancel() }
            var arrivals = held.makeAsyncIterator()
            let a = try #require(await arrivals.next())
            let (started, start) = AsyncStream.makeStream(of: Void.self)
            let queued = Task {
              start.finish()
              try await client.setClipboardText("cancelled") {
                Issue.record("A cancelled copy was allowed to start")
              }
            }
            for await _ in started {}
            queued.cancel()
            await #expect(throws: CancellationError.self) { try await queued.value }
            try a.reply(#"{"v":1,"ok":true}"#)
            try await first.value
          }
        })
    }

    @Test(arguments: [true, false], [true, false])
    func manualAndAutomaticCopiesWaitForEachOther(manualFirst: Bool, atConnect: Bool) async throws {
      let greeting = Data("OK 1024\n".utf8)
      let ok = #"{"v":1,"ok":true}"#
      let writes = Mutex<[String]>([])
      let (held, hold) = AsyncStream.makeStream(of: GuestConnection.self)
      defer { hold.finish() }
      try await withTemporaryFolder { runtime in
        try await withGuest(
          in: runtime, connections: 2, handshake: "",
          script: { guest in
            if atConnect { hold.yield(guest) } else { try guest.write(greeting) }
            guard let text = try guest.request()["text"] as? String else {
              throw GuestPeerError("Missing clipboard text.")
            }
            writes.withLock { $0.append(text) }
            if atConnect { try guest.reply(ok) } else { hold.yield(guest) }
          },
          test: { client in
            try await bounded { @MainActor in
              func release(_ guest: GuestConnection) throws {
                if atConnect { try guest.write(greeting) } else { try guest.reply(ok) }
              }
              let first = Task {
                if manualFirst {
                  try await client.setClipboardText("A")
                } else {
                  #expect(await client.forwardClipboardText("A") { true })
                }
              }
              defer { first.cancel() }
              var arrivals = held.makeAsyncIterator()
              let a = try #require(await arrivals.next())

              // On this actor the second copy gets to its first suspension
              // before the test can release the first connection.
              let (started, start) = AsyncStream.makeStream(of: Void.self)
              var released = false
              let next = Task {
                let other = GuestClient(runtime: runtime)
                start.finish()
                if manualFirst {
                  var checks = 0
                  let handled = await other.forwardClipboardText("B") {
                    #expect(released)
                    checks += 1
                    return true
                  }
                  // Recheck after waiting, then again after connecting.
                  #expect(checks == 2)
                  #expect(handled)
                } else {
                  try await other.setClipboardText("B") { #expect(released) }
                }
              }
              defer { next.cancel() }
              for await _ in started {}
              try await checkOtherGuest()
              if !atConnect { first.cancel() }  // A submitted write still needs its reply.
              try release(a)
              released = true
              try await first.value
              let b = try #require(await arrivals.next())
              try release(b)
              try await next.value
              #expect(writes.withLock { $0 } == ["A", "B"])
            }
          })
      }
    }

    // A different instance must be able to answer while A is still held.
    private func checkOtherGuest() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": "C"])
          try guest.reply(#"{"v":1,"ok":false,"error":"refused"}"#)
        },
        test: { client in
          await expectError(GuestError.rejected("refused")) {
            try await client.setClipboardText("C")
          }
        })
    }

    @Test func pausingAfterSubmissionStillLetsTheGuestConfirmTheWrite() async throws {
      let sending = Mutex<Task<Bool, Never>?>(nil)
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": "Mac"])
          guard let task = sending.withLock({ $0 }) else { throw GuestPeerError("No write.") }
          task.cancel()
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          let task = sending.withLock { pending in
            let task = Task { await client.forwardClipboardText("Mac") { true } }
            pending = task
            return task
          }
          let handled = try await bounded { await task.value }
          #expect(handled)
        })
    }

    @Test func sendsTextCopiedElsewhereOnceWhenAWindowBecomesKey() {
      var changes = GuestClipboardChanges()
      var reports = GuestClipboardReports()
      func forwarded(_ counts: [Int]) -> [Int] {
        counts.filter { reports.shouldReport($0) && changes.shouldRead($0) }
      }
      // Sync was turned on after the fourth copy, which stays private.
      changes.reset(to: 4)
      reports.becameKey()
      #expect(forwarded([4, 4, 4]) == [])
      // The user copies in another app while no window is key.
      reports.becameKey()
      #expect(forwarded([5, 5, 5, 6, 6]) == [5, 6])
      reports.becameKey()
      #expect(forwarded([6, 6]) == [])
    }

    @Test func focusLossBeforeWritingAllowsARetryButALostReplyDoesNot() async throws {
      try await withGuest(
        script: { try $0.waitForClose() },
        test: { client in
          let handled = await client.forwardClipboardText("Mac") { false }
          #expect(!handled)
        })
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": "Mac"])
          // Close without a reply after accepting the whole frame.
        },
        test: { client in
          let handled = await client.forwardClipboardText("Mac") { true }
          #expect(handled)
        })
    }

    @Test func aPauseOnlyRetriesCopiesThatHaveNotBeenSent() {
      var changes = GuestClipboardChanges()
      changes.reset(to: 4)
      let first = changes.shouldRead(5)
      let duplicate = changes.shouldRead(5)
      changes.cancelRead()
      let resumed = changes.shouldRead(5)
      let sent = changes.finishRead(5, handled: true)
      changes.cancelRead()
      let repeated = changes.shouldRead(5)
      #expect(first && !duplicate)
      #expect(resumed && sent && !repeated)
    }

    @Test func losingFocusDoesNotConsumeACopyOrUndoANewerChange() {
      var changes = GuestClipboardChanges()
      changes.reset(to: 4)
      _ = changes.shouldRead(5)
      changes.finishRead(5, handled: false)
      let retry = changes.shouldRead(5)
      changes.reset(to: 6)
      let late = changes.finishRead(5, handled: true)
      let echo = changes.shouldRead(6)
      #expect(retry)
      #expect(!late && !echo)
    }

    @Test func manualCopiesStillComeFromAndroidWhenMonitoringResumes() {
      var reports = GuestClipboardReports()
      _ = reports.shouldReport(5, fromAndroid: true)
      reports.becameKey()
      let origins = [5, 5, 6].compactMap { count in
        reports.shouldReport(count) ? reports.isFromAndroid : nil
      }
      #expect(origins == [true, true, false])
    }

    @Test func aWindowReportsTwiceInCaseTheFirstComesTooSoon() {
      var reports = GuestClipboardReports()
      reports.becameKey()
      let reported = [5, 5, 5, 6, 6].map { reports.shouldReport($0) }
      #expect(reported == [true, true, false, true, false])
    }

    @Test func readsNothingBeforeItHasAStartingPoint() {
      var changes = GuestClipboardChanges()
      let first = changes.shouldRead(4)
      #expect(!first)
    }

    @Test func filtersPrivateClipsFilesAndLargeUTF8() {
      let text = "public.utf8-plain-text"
      #expect(GuestClipboardChanges.allowsText(types: [text]))
      #expect(!GuestClipboardChanges.allowsText(types: ["public.rtf"]))
      for type in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "public.file-url"]
      {
        #expect(!GuestClipboardChanges.allowsText(types: [text, type]))
      }
      let limit = String(repeating: "é", count: 1 << 19)
      #expect(!GuestClipboardChanges.fits(""))
      #expect(GuestClipboardChanges.fits(limit))
      #expect(!GuestClipboardChanges.fits(limit + "!"))
    }

    @Test func linkSlashesDoNotUseUpTheClipboardFrame() async throws {
      // The frame takes 955,038 bytes, or 1,090,038 if each slash is escaped.
      let link = "https://example.test/" + String(repeating: "東京/", count: 24) + "\n"
      let text = String(repeating: link, count: 5_000)
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": text])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in try await client.setClipboardText(text) })
    }

    @Test func encodedRequestLimitIncludesEscapes() async {
      let client = GuestClient(runtime: URL(fileURLWithPath: "/nonexistent"))
      let text = String(repeating: "\n", count: 1 << 19)
      #expect(GuestClipboardChanges.fits(text))
      await expectError(PlayerError("The request exceeds the guest's 1 MiB limit.")) {
        try await client.setClipboardText(text)
      }
    }

    @Test func rejectsSequenceGaps() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.watch"])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"changed","seq":2,"text":"gap"}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            try await GuestClipboardSession(guest: client).watch { event in
              #expect(event == .ready)
            }
          }
        })
    }

    @Test func busyIsTemporary() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.watch"])
          try guest.reply(#"{"v":1,"ok":false,"code":"busy","error":"already watching"}"#)
        },
        test: { client in
          let session = GuestClipboardSession(guest: client)
          await expectError(SharingError.busy) { try await session.watch { _ in } }
          #expect(await session.isSupported)
        })
    }

    @Test func unknownOperationDisablesWatchUntilReconnect() async throws {
      var saved: GuestClipboardSession?
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.watch"])
          try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          let session = GuestClipboardSession(guest: client)
          saved = session
          try await session.watch { _ in Issue.record("Unexpected event") }
          #expect(await session.isSupported == false)
        })
      try await saved?.watch { _ in Issue.record("Unexpected retry") }
    }

    @Test func cancellationReleasesTheOnlyWatch() async throws {
      let (events, ready) = AsyncStream.makeStream(of: Void.self)
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.watch"])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let task = Task {
            defer { ready.finish() }
            try await GuestClipboardSession(guest: client).watch { _ in ready.yield() }
          }
          defer { task.cancel() }
          let result = try await bounded {
            try #require(await events.first { _ in true } != nil)
            task.cancel()
            return await task.result
          }
          #expect(throws: CancellationError.self) { try result.get() }
        })
    }
  }
#endif
