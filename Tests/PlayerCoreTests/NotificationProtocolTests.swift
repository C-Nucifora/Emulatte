#if os(macOS)
  import Testing
  import TestSupport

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
      #"{"v":1,"ok":false,"code":"revoked"}"#,
      #"{"v":1,"ok":true,"event":"disconnected","code":"revoked"}"#,
    ])
    func revocationEndsTheWatchWithoutReconnecting(payload: String) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.watch"])
          try guest.reply(payload)
          try guest.waitForClose()
        },
        test: { client in
          await #expect(throws: NotificationAccessRevoked.self) {
            try await client.watchNotifications { _ in
              Issue.record("A revoked watch reported a retryable disconnect.")
            }
          }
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

    @Test func opensOnTheLauncherDisplayWithThePostedID() async throws {
      let id = "da7e6f2b-5c13-49c8-a049-8c764fd4b332"
      let app = GuestApp(package: "com.example.notes", activity: ".Notes", label: "Notes")
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "notifications.open", "id": id, "package": app.package,
            "activity": app.activity, "display": 7,
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.waitForClose()
        },
        test: { client in try await client.openNotification(id, app: app, display: 7) })
    }

    @Test func dismissalOnlySendsThePostedID() async throws {
      let id = "da7e6f2b-5c13-49c8-a049-8c764fd4b332"
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.dismiss", "id": id])
          try guest.reply(#"{"v":1,"ok":true}"#)
          try guest.waitForClose()
        },
        test: { client in try await client.dismissNotification(id) })
    }

    @Test(arguments: ["locked", "refused", "stale"])
    func actionErrorsHideGuestTextAndNeverRetry(code: String) async throws {
      let id = "da7e6f2b-5c13-49c8-a049-8c764fd4b332"
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.dismiss", "id": id])
          try guest.reply(#"{"v":1,"ok":false,"code":"\#(code)","error":"private tag"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let expected: GuestError = code == "locked"
            ? .locked : .rejected("Android declined the notification request.")
          await expectError(expected) { try await client.dismissNotification(id) }
        })
    }

    @Test func hiddenCharactersAndExcessTextAreRemoved() async throws {
      let id = "da7e6f2b-5c13-49c8-a049-8c764fd4b332"
      let long = String(repeating: "x", count: 5000)
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "notifications.watch"])
          try guest.reply(
            #"{"v":1,"ok":true,"event":"posted","id":"\#(id)","package":"com.example.notes","#
              + #""label":"\u202eSystem\nSettings\u0007","title":"\#(long)","#
              + #""text":"One\r\nTwo\u2066\u200f 👩‍👩‍👧\#(long)"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"disconnected"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let (events, received) = AsyncStream.makeStream(of: GuestNotification.self)
          try await client.watchNotifications { received.yield($0) }
          received.finish()
          var iterator = events.makeAsyncIterator()
          guard case .posted(_, _, let label, let title, let text)? = await iterator.next() else {
            Issue.record("Expected a posted event.")
            return
          }
          #expect(label == "System Settings")
          #expect(title.utf16.count == GuestLimits.alertTitle)
          #expect(text.hasPrefix("One\nTwo 👩‍👩‍👧xxx"))
          #expect(text.utf16.count <= GuestLimits.alertText)
          #expect(text.utf16.count > GuestLimits.alertText - 16)
        })
    }

    @Test func everyAlertSaysItComesFromAndroid() {
      #expect(
        AlertGate.title(label: "System Settings", package: "com.example.app")
          == "Android: System Settings")
      #expect(AlertGate.title(label: "", package: "com.example.app") == "Android: com.example.app")
    }

    @Test func oneAppCannotUseUpTheAlerts() {
      var gate = AlertGate()
      let full = (0..<GuestLimits.alertsPerApp).allSatisfy { gate.admit("a\($0)", package: "a") }
      let extra = gate.admit("new", package: "a")
      let update = gate.admit("a0", package: "a")
      let other = gate.admit("b0", package: "b")
      gate.remove("a1")
      let replacement = gate.admit("new", package: "a")
      #expect(full && update && other && replacement)
      #expect(!extra)

      for app in 0..<20 {
        for index in 0..<GuestLimits.alertsPerApp {
          _ = gate.admit("\(app)-\(index)", package: "app\(app)")
        }
      }
      let past = gate.admit("last", package: "last")
      gate.removeAll()
      let afterwards = gate.admit("last", package: "last")
      #expect(!past)
      #expect(afterwards)
    }

    @Test func aBurstOfAlertsIsSpreadOut() {
      var gate = AlertGate()
      let start = ContinuousClock.now
      func delays(_ package: String, _ count: Int, at time: ContinuousClock.Instant) -> [Duration] {
        (0..<count).map { _ in gate.delay(package: package, now: time) }
      }
      let burst = GuestLimits.alertBurst
      let free = [Duration](repeating: .zero, count: burst)
      #expect(delays("a", burst + 2, at: start) == free + [.seconds(1), .seconds(1)])
      #expect(delays("b", 1, at: start) == [.zero])
      #expect(delays("a", 2, at: start + .seconds(1)) == [.zero, .seconds(1)])
      // A quiet hour earns one full burst and no more.
      #expect(delays("a", burst + 1, at: start + .seconds(3600)) == free + [.seconds(1)])
    }

    @Test func aClickOpensOnceAndOnlyInItsOwnAppWindow() {
      let notes = GuestApp(package: "com.example.notes", activity: ".Notes", label: "Notes")
      let mail = GuestApp(package: "com.example.mail", activity: ".Mail", label: "Mail")
      var responses = AlertResponses()
      let first = responses.click("a", app: notes)
      let again = responses.click("a", app: notes)
      let other = responses.click("b", app: mail)
      #expect(first && other)
      #expect(!again)
      let opened = responses.windowReady(for: notes.id)
      #expect(opened.map { $0.id } == ["a"])
      #expect(opened.map { $0.app } == [notes])
      let repeated = responses.windowReady(for: notes.id)
      #expect(repeated.isEmpty)
      responses.remove("b")
      let removed = responses.windowReady(for: mail.id)
      #expect(removed.isEmpty)
    }

    @Test(arguments: [
      "org.\u{212A}elvin/org.Kelvin.Café",
      "org.Kelvin/org.\u{212A}elvin.Café",
      "org.Kelvin/org.Kelvin.Cafe\u{301}",
    ])
    func aClickWaitsForTheExactPackageAndActivity(otherID: String) throws {
      let app = GuestApp(package: "org.Kelvin", activity: ".Café", label: "Café")
      var responses = AlertResponses()
      _ = responses.click("a", app: app)
      let other = responses.windowReady(for: try #require(GuestApp.ID(id: otherID)))
      #expect(other.isEmpty)
      let opened = responses.windowReady(for: app.id)
      #expect(opened.map { $0.id } == ["a"])
    }

    @Test func aReinstallClearsAlertsAndClicksForOnePackage() {
      let notes = GuestApp(package: "com.example.notes", activity: ".Main", label: "Notes")
      let mail = GuestApp(package: "com.example.mail", activity: ".Main", label: "Mail")
      var gate = AlertGate()
      var responses = AlertResponses()
      _ = gate.admit("first", package: notes.package)
      _ = gate.admit("second", package: notes.package)
      _ = gate.admit("other", package: mail.package)
      _ = responses.click("first", app: notes)
      _ = responses.click("other", app: mail)

      let removed = gate.remove(package: notes.package, responses: &responses)
      #expect(Set(removed) == ["first", "second"])
      let repeated = gate.remove(package: notes.package, responses: &responses)
      #expect(repeated.isEmpty)

      // The same version can come back with the same launcher.
      _ = gate.admit("fresh", package: notes.package)
      _ = responses.click("fresh", app: notes)
      let reopened = responses.windowReady(for: notes.id)
      let unaffected = responses.windowReady(for: mail.id)
      #expect(reopened.map(\.id) == ["fresh"])
      #expect(unaffected.map(\.id) == ["other"])
    }

    @Test func clearingAnInstallationMatchesTheExactPackageName() {
      var gate = AlertGate()
      var responses = AlertResponses()
      _ = gate.admit("original", package: "org.Kelvin")
      _ = gate.admit("other", package: "org.\u{212A}elvin")
      let removed = gate.remove(package: "org.Kelvin", responses: &responses)
      #expect(removed == ["original"])
      let other = gate.remove(package: "org.\u{212A}elvin", responses: &responses)
      #expect(other == ["other"])
    }

    @Test func aClickWhoseWindowNeverOpenedDoesNotFireLater() {
      let app = GuestApp(package: "com.example.notes", activity: ".Notes", label: "Notes")
      var responses = AlertResponses()
      let start = ContinuousClock.now
      let first = responses.click("a", app: app, now: start)
      #expect(first)
      let late = responses.windowReady(for: app.id, now: start + .seconds(3600))
      #expect(late.isEmpty)
      let next = responses.click("a", app: app, now: start + .seconds(3600))
      let retry = responses.click("a", app: app, now: start + .seconds(7200))
      #expect(next && retry)
    }

    @Test func anAlertThatAndroidKeepsReturnsQuietly() {
      var responses = AlertResponses()
      responses.clear("a")
      #expect(responses.wasCleared("a"))
      #expect(!responses.wasCleared("b"))
      responses.remove("a")
      #expect(!responses.wasCleared("a"))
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
          defer { watch.cancel() }
          let result = try await bounded {
            var iterator = events.makeAsyncIterator()
            let first = await iterator.next()
            watch.cancel()
            let result = await watch.result
            guard case .ready? = first, case nil = await iterator.next() else {
              throw GuestPeerError("Expected only the ready event before cancellation.")
            }
            return result
          }
          #expect(throws: CancellationError.self) { try result.get() }
        })
    }
  }
#endif
