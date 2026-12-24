#if os(macOS)
  import Testing

  @testable import PlayerCore

  @Suite("Guest notifications", .timeLimit(.minutes(1)))
  struct NotificationProtocolTests {
    @Test func deliversThePostAndItsRemovalBeforeDisconnecting() async throws {
      let id = "da7e6f2b-5c13-49c8-a049-8c764fd4b332"
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.watch"])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.reply(
            #"{"v":1,"ok":true,"event":"posted","id":"\#(id)","package":"com.example.notes","#
              + #""label":"Notes","title":"Reminder","text":"Café at noon"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"removed","id":"\#(id)"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"disconnected"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let (events, received) = AsyncStream.makeStream(of: GuestNotification.self)
          try await client.watchNotifications { received.yield($0) }
          received.finish()
          var iterator = events.makeAsyncIterator()
          guard case .ready? = await iterator.next(),
            case .posted(let posted, let package, let label, let title, let text)? =
              await iterator.next(),
            case .removed(let removed)? = await iterator.next(),
            case .disconnected? = await iterator.next(),
            case nil = await iterator.next()
          else {
            Issue.record("Expected ready, posted, removed and disconnected in order.")
            return
          }
          #expect(posted == id)
          #expect(package == "com.example.notes")
          #expect(label == "Notes")
          #expect(title == "Reminder")
          #expect(text == "Café at noon")
          #expect(removed == id)
        })
    }

    @Test(arguments: [
      "not JSON",
      #"{"v":1,"ok":true,"event":"removed","id":"not-a-uuid"}"#,
      #"{"v":1,"ok":true,"event":"posted","id":"da7e6f2b-5c13-49c8-a049-8c764fd4b332","#
        + #""package":"com.example.notes","label":"Notes","title":"Missing text"}"#,
    ])
    func rejectsCorruptEventsWithoutDeliveringThem(payload: String) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.watch"])
          try guest.reply(payload)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            try await client.watchNotifications { _ in
              Issue.record("The watch delivered a corrupt event.")
            }
          }
        })
    }

    @Test func cancellingAnIdleWatchClosesTheConnection() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.watch"])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let (events, received) = AsyncStream.makeStream(of: GuestNotification.self)
          let watch = Task {
            defer { received.finish() }
            try await client.watchNotifications { received.yield($0) }
          }
          var iterator = events.makeAsyncIterator()
          let first = await iterator.next()
          watch.cancel()
          await expectError(CancellationError()) { try await watch.value }
          guard case .ready? = first, case nil = await iterator.next() else {
            Issue.record("Expected only the ready event before cancellation.")
            return
          }
        })
    }
  }
#endif
