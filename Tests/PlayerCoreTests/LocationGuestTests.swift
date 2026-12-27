#if os(macOS)
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Guest location setting", .timeLimit(.minutes(1)))
  struct LocationGuestTests {
    @Test(arguments: [true, false])
    func sendsTheSetting(enabled: Bool) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "location.set", "enabled": enabled])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          let result = try await beforeDeadline(.seconds(10)) { try await client.setLocationEnabled(enabled) }
          #expect(result == .applied)
        })
    }

    @Test func reportsAnOlderImageAsUnsupported() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "location.set", "enabled": false])
          try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          let result = try await beforeDeadline(.seconds(10)) { try await client.setLocationEnabled(false) }
          #expect(result == .unsupported)
        })
    }

    @Test func throwsOtherRefusals() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "location.set", "enabled": true])
          try guest.reply(#"{"v":1,"ok":false,"error":"Android refused"}"#)
        },
        test: { client in
          await expectError(GuestError.rejected("Android refused")) {
            _ = try await beforeDeadline(.seconds(10)) { try await client.setLocationEnabled(true) }
          }
        })
    }
  }
#endif
