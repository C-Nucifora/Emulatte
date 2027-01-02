#if os(macOS)
  import Darwin
  import EngineClient
  import Foundation
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Guest connection failures", .timeLimit(.minutes(1)))
  struct GuestFailureTests {
    @Test func aRefusedReopenSuggestsRefreshingTheAppList() throws {
      let failed = EngineError.connectionRefused(result: LinkRefusal.failed.rawValue)
      let advice = try #require(BootFailure.reopenAdvice(failed))
      #expect(advice.contains("File > Reopen App"))
      #expect(advice.contains("Applications") && advice.contains("Refresh"))
      #expect(!advice.localizedCaseInsensitiveContains("restart"))
      let rejection = GuestError.rejected("No such activity")
      #expect(BootFailure.reopenAdvice(rejection) == "\(rejection.localizedDescription)\n\n\(advice)")
      // Keep the specific messages for other failures, even on a retry.
      #expect(BootFailure.reopenAdvice(GuestError.locked) == nil)
      #expect(BootFailure.reopenAdvice(EngineError.disconnected) == nil)
      #expect(BootFailure.reopenAdvice(EngineError.connectionRefused(result: LinkRefusal.noPanel.rawValue)) == nil)
    }

    @Test func unavailableServiceOnlyNamesThePortInDevelopmentBuilds() {
      let failure = GuestError.unavailable
      let development = RuntimeLabels(development: true)
      #expect(BootFailure.connection(failure, labels: development).contains("5701"))
      let message = BootFailure.connection(failure, labels: .packaged)
      #expect(message == "Android isn’t ready. Wait a moment and try again.")
      let stopping = BootFailure.connection(failure, labels: .packaged, stopping: true)
      #expect(!stopping.contains("5701"))
    }

    @Test(arguments: [
      "not JSON",
      #"{"v":2,"ok":true,"sdk":37,"apps":[]}"#,
      #"{"ok":true,"sdk":37,"apps":[]}"#,
      #"{"v":1,"sdk":37,"apps":[]}"#,
      #"{"v":1,"ok":true,"sdk":37}"#,
      #"{"v":1,"ok":true,"sdk":0,"apps":[]}"#,
    ])
    func rejectsAnInvalidReply(reply: String) async throws {
      try await expectListFailure(GuestError.invalidReply) { try $0.reply(reply) }
    }

    @Test(arguments: [
      ("list", #""sdk":1,"apps":[{"package":"example","activity":".Main","label":3}]"#),
      ("list", #""sdk":-1,"apps":[]"#),
      ("list", #""sdk":1,"apps":["#),
      ("app.info", #""label":"Notes","versionCode":"1""#),
      ("icon", #""adaptive":true"#),
      ("icon", #""png":"not base64""#),
      ("icon", #""png":"AQI=","adaptive":1"#),
      ("displays", #""displays":[{"id":0,"port":0,"width":1,"height":1}]"#),
      ("displays", #""displays":{}"#),
    ])
    func mapsMalformedPayloadsToInvalidReply(operation: String, fields: String) async throws {
      try await withGuest(
        script: { guest in
          _ = try guest.request()
          try guest.reply(#"{"v":1,"ok":true,\#(fields)}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            switch operation {
            case "list": _ = try await client.list()
            case "app.info": _ = try await client.appInfo(package: "example")
            case "icon": _ = try await client.icon(package: "example", size: 192)
            case "displays": _ = try await client.displays()
            default: Issue.record("Unknown test operation \(operation)")
            }
          }
        })
    }

    @Test func rejectsTheWholeLibraryBeforeDecodingApps() async throws {
      try await expectListFailure(GuestError.replyTooLarge) { guest in
        let apps = String(repeating: "{},", count: 16_384) + "{}"
        try guest.reply(#"{"v":1,"ok":true,"sdk":37,"apps":[\#(apps)]}"#)
      }
    }

    @Test(arguments: [48, 49, 1023, 1024])
    func iconRequestsKeepPixelSizeSeparateFromReplyBytes(size: Int) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "icon", "package": "example", "size": size])
          try guest.reply(#"{"v":1,"ok":true,"png":"AQI=","adaptive":true}"#)
        },
        test: { client in
          let icon = try await client.icon(package: "example", size: size)
          #expect(icon.adaptive && icon.png == Data([1, 2]))
        })
    }

    @Test(arguments: [0, (16 << 20) + 1] as [UInt32])
    func rejectsAReplyLengthOutsideTheLimits(length: UInt32) async throws {
      let failure: GuestError = length == 0 ? .invalidReply : .replyTooLarge
      try await expectListFailure(failure) { guest in
        try guest.write(withUnsafeBytes(of: length.bigEndian) { Data($0) })
      }
    }

    @Test(
      arguments: [
        (#"{"v":1,"ok":false,"error":"Unlock Android first."}"#, "Unlock Android first."),
        (#"{"v":1,"ok":false}"#, "Android declined the request."),
      ] as [(String, String)])
    func reportsARejection(reply: String, message: String) async throws {
      try await expectListFailure(GuestError.rejected(message)) { try $0.reply(reply) }
    }

    // Nothing, half of the length, then a whole length with one byte of its body.
    @Test(arguments: [Data(), Data([0, 0]), Data([0, 0, 0, 8, 0x7b])])
    func reportsAConnectionClosedBeforeTheReplyEnds(partial: Data) async throws {
      try await expectListFailure(GuestError.transport(ECONNRESET)) { try $0.write(partial) }
    }

    // The client gives up on a line once it has 14 bytes without a newline.
    @Test(arguments: ["NO\n", "OK x\n", String(repeating: "x", count: 14)])
    func rejectsABadHandshake(handshake: String) async throws {
      try await withGuest(
        handshake: handshake,
        script: { _ in },
        test: { client in
          await expectError(GuestError.unavailable) { _ = try await client.list() }
        })
    }

    @Test func aGuestThatNeverAnswersEndsTheWait() async throws {
      let deadline = ManualDeadline()
      try await withGuest(
        script: { guest in
          try expectList(guest)
          deadline.fire()
          try guest.waitForClose()
        },
        test: { client in
          let hurried = client.answering(within: .milliseconds(100))
          await expectError(GuestError.transport(ETIMEDOUT)) {
            _ = try await bounded {
              try await QueueDeadline.$schedule.withValue(deadline.schedule) { try await hurried.list() }
            }
          }
        })
      #expect(deadline.limit == .milliseconds(100))
    }

    @Test func aPromptWaitsForThePersonHoweverLongItTakes() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "uninstall", "package": "org.example"])
          usleep(400_000)
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          var client = client
          client.replyTimeout = .milliseconds(100)
          try await client.uninstall(package: "org.example")
        })
    }

    /// The control socket of a stuck engine accepts connections and says nothing.
    @Test func aStuckEngineStillGetsAndroidAskedToShutDown() async throws {
      try await withTemporaryFolder { runtime in
        let silent = try GuestListener(path: runtime.appending(path: "control.sock").path)
        try await withGuest(
          in: runtime,
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "shutdown"])
            try guest.reply(#"{"v":1,"ok":true}"#)
          },
          test: { client in
            let control = try EngineControl(
              socketPath: runtime.appending(path: "control.sock").path)
            defer { control.close() }
            try await client.shutdown(resuming: control, within: .milliseconds(100))
          })
        withExtendedLifetime(silent) {}
      }
    }

    @Test func cancellingAPendingReplyClosesTheConnection() async throws {
      let (received, signal) = AsyncStream.makeStream(of: Void.self)
      try await withGuest(
        script: { guest in
          defer { signal.finish() }
          try expectList(guest)
          signal.yield()
          try guest.waitForClose()
        },
        test: { client in
          let call = Task {
            // Ends the wait below if the call fails before the guest gets its request.
            defer { signal.finish() }
            // Keep the socket deadline in case cancellation stops closing the connection.
            _ = try await client.exchange(
              Data(#"{"v":1,"op":"list"}"#.utf8), timeout: client.replyTimeout)
          }
          defer { call.cancel() }
          let result = try await bounded {
            try #require(await received.first { _ in true } != nil)
            call.cancel()
            return await call.result
          }
          #expect(throws: CancellationError.self) { try result.get() }
        })
    }

    @Test func aGuestThatNeverFinishesItsReplyIsGivenUp() async throws {
      let deadline = ManualDeadline()
      try await withGuest(
        script: { guest in
          try expectList(guest)
          // The same deadline must still end the exchange partway through a frame.
          for byte: UInt8 in [0, 0, 1, 0, 0x20, 0x20] { try guest.write(Data([byte])) }
          deadline.fire()
          try guest.waitForClose()
        },
        test: { client in
          await expectError(GuestError.transport(ETIMEDOUT)) {
            _ = try await bounded {
              try await QueueDeadline.$schedule.withValue(deadline.schedule) {
                try await client.exchange(
                  Data(#"{"v":1,"op":"list"}"#.utf8), timeout: .milliseconds(300))
              }
            }
          }
        })
      #expect(deadline.limit == .milliseconds(300))
    }

    @Test func aQuickReplyIsNotAffectedByTheTimeLimit() async throws {
      try await withGuest(
        script: { guest in
          try expectList(guest)
          try guest.reply("{}")
        },
        test: { client in
          let body = try await client.exchange(
            Data(#"{"v":1,"op":"list"}"#.utf8), timeout: client.replyTimeout)
          #expect(body == Data("{}".utf8))
        })
    }

    @Test func anAlreadyCancelledCallThrowsCancellationError() async throws {
      // No socket exists here, so an uncancelled call would fail with a transport error.
      let client = GuestClient(runtime: URL(filePath: "/nonexistent-\(UUID().uuidString)"))
      let call = Task {
        cancelCurrentTask()
        _ = try await client.list()
      }
      let result = try await bounded { await call.result }
      #expect(throws: CancellationError.self) { try result.get() }
    }
  }

  private func expectList(_ guest: GuestConnection) throws {
    try guest.expectRequest(["v": 1, "op": "list"])
  }

  /// Answers one `list` request with `answer`, then hangs up.
  private func expectListFailure(
    _ expected: any Error, answer: @escaping @Sendable (GuestConnection) throws -> Void
  ) async throws {
    try await withGuest(
      script: { guest in
        try expectList(guest)
        try answer(guest)
      },
      test: { client in
        await expectError(expected) { _ = try await client.list() }
      })
  }

  // A synchronous caller avoids the async overload of withUnsafeCurrentTask.
  private func cancelCurrentTask() {
    withUnsafeCurrentTask { $0?.cancel() }
  }
#endif
