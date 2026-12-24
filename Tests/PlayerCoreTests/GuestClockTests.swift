#if os(macOS)
  import Foundation
  import Synchronization
  import Testing

  @testable import PlayerCore

  @Suite("Guest clock sync", .timeLimit(.minutes(1)))
  struct GuestClockTests {
    @Test func sendsEpochMillisAndTimeZone() async throws {
      let millis: Int64 = 1_798_070_400_500
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "clock.set", "millis": millis, "timezone": "Australia/Brisbane",
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          let result = try await client.setClock(
            Date(timeIntervalSince1970: 1_798_070_400.5),
            timeZone: TimeZone(identifier: "Australia/Brisbane"))
          #expect(result == .synced)
        })
    }

    @Test func omitsTimeZoneWhenAbsentOrEmpty() async throws {
      let millis: Int64 = 1_798_070_400_000
      for zone: String? in [nil, ""] {
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
            try guest.reply(#"{"v":1,"ok":true}"#)
          },
          test: { client in
            let result = try await client.setClock(millis: millis, timeZone: zone)
            #expect(result == .synced)
          })
      }
    }

    @Test func treatsUnknownOperationAsUnsupportedWithoutThrowing() async throws {
      let millis: Int64 = 1_798_070_400_000
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
          try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          let result = try await client.setClock(millis: millis, timeZone: nil)
          #expect(result == .unsupported)
        })
    }

    @Test func rejectsOtherGuestErrorsAndMalformedReplies() async throws {
      let millis: Int64 = 1_798_070_400_000
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
          try guest.reply(#"{"v":1,"ok":false,"error":"Android refused the time"}"#)
        },
        test: { client in
          await expectError(GuestError.rejected("Android refused the time")) {
            _ = try await client.setClock(millis: millis, timeZone: nil)
          }
        })

      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
          try guest.reply(#"{"v":2,"ok":true}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            _ = try await client.setClock(millis: millis, timeZone: nil)
          }
        })
    }

    @Test func cancellingPendingClockSyncClosesConnection() async throws {
      let millis: Int64 = 1_798_070_400_000
      let (received, signal) = AsyncStream.makeStream(of: Void.self)
      try await withGuest(
        script: { guest in
          defer { signal.finish() }
          try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
          signal.yield()
          try guest.waitForClose()
        },
        test: { client in
          let call = Task {
            defer { signal.finish() }
            _ = try await client.setClock(millis: millis, timeZone: nil)
          }
          var iterator = received.makeAsyncIterator()
          _ = await iterator.next()
          call.cancel()
          await expectError(CancellationError()) { try await call.value }
        })
    }

    @Test func sessionStopsTryingAfterUnknownOperation() async throws {
      let millis: Int64 = 1_798_070_400_000
      let attempts = Mutex(0)
      var savedSession: GuestClockSession?
      try await withGuest(
        script: { guest in
          attempts.withLock { $0 += 1 }
          try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
          try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          let session = GuestClockSession(guest: client)
          savedSession = session
          let first = await session.sync(millis: millis, timeZone: nil)
          #expect(first == .unsupported)
          #expect(await session.isSupported == false)
        })
      // Socket is now gone; a second sync must return .unsupported without connecting.
      let second = await savedSession?.sync(millis: millis + 5000, timeZone: nil)
      #expect(second == .unsupported)
      #expect(attempts.withLock { $0 } == 1)
    }

    @Test func sessionKeepsRetryingAfterTransientFailure() async throws {
      let millis: Int64 = 1_798_070_400_000
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clock.set", "millis": millis])
          try guest.reply(#"{"v":1,"ok":false,"error":"Android refused the time"}"#)
        },
        test: { client in
          let session = GuestClockSession(guest: client)
          let result = await session.sync(millis: millis, timeZone: nil)
          #expect(result == nil)
          #expect(await session.isSupported == true)
        })
    }
  }
#endif
