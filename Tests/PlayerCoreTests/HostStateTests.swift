#if os(macOS)
  import EngineClient
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  private let everything = """
    {"v":1,"ok":true,"held":[],"following":["appearance","hour24","fontScale","languages",\
    "reduceMotion","increaseContrast"]}
    """
  /// A guest from before motion and contrast: no `held`, and neither name.
  private let older =
    #"{"v":1,"ok":true,"following":["appearance","hour24","fontScale","languages"]}"#
  private let unknown = #"{"v":1,"ok":false,"error":"unknown operation"}"#

  @Suite("Guest host state", .timeLimit(.minutes(1)))
  struct HostStateTests {
    @Test func sendsEveryField() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "host.state", "appearance": "dark", "languages": ["en-AU", "fr-FR"],
            "hour24": false, "fontScale": 1.25, "reduceMotion": true, "increaseContrast": false,
            "resume": ["appearance", "hour24", "reduceMotion"],
          ])
          try guest.reply(everything)
        },
        test: { client in
          let result = try await client.setHostState(
            GuestHostState(
              appearance: .dark, languages: ["en-AU", "fr-FR"], hour24: false, fontScale: 1.25,
              reduceMotion: true, increaseContrast: false),
            resume: [.reduceMotion, .hour24, .appearance])
          #expect(result == .applied(following: Set(GuestHostState.Item.allCases)))
        })
    }

    @Test func omitsAbsentFieldsAndIgnoresUnknownItems() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "host.state", "hour24": true])
          try guest.reply(
            #"{"v":1,"ok":true,"following":["hour24","wallpaper"],"#
              + #""held":["reduceMotion","increaseContrast"]}"#)
        },
        test: { client in
          let result = try await client.setHostState(GuestHostState(hour24: true))
          #expect(result == .applied(following: [.hour24]))
        })
    }

    @Test func anOlderGuestLacksMotionAndContrast() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "host.state", "reduceMotion": true])
          try guest.reply(older)
        },
        test: { client in
          let result = try await client.setHostState(GuestHostState(reduceMotion: true))
          #expect(
            result
              == .applied(
                following: [.appearance, .languages, .hour24, .fontScale],
                unsupported: GuestHostState.Item.accessibility))
          var following = HostStateFollowing(off: [])
          following.received(result, resumed: [:])
          // Not knowing an item is different from the user changing it.
          #expect(following.held.isEmpty)
          #expect(following.unsupported == GuestHostState.Item.accessibility)
          following.disconnected()
          #expect(following.unsupported.isEmpty)
        })
    }

    @Test func dropsResumeNamesThatAnOlderGuestRejects() async throws {
      let attempts = Mutex(0)
      try await withTemporaryFolder { runtime in
        try await withGuest(
          in: runtime, connections: 2,
          script: { guest in
            let attempt = attempts.withLock {
              $0 += 1
              return $0
            }
            let resume =
              attempt == 1 ? ["hour24", "reduceMotion", "increaseContrast"] : ["hour24"]
            try guest.expectRequest([
              "v": 1, "op": "host.state", "hour24": true, "resume": resume,
            ])
            try guest.reply(
              attempt == 1
                ? #"{"v":1,"ok":false,"error":"resume holds an unknown item"}"# : older)
          },
          test: { client in
            let result = try await client.setHostState(
              GuestHostState(hour24: true),
              resume: [.hour24, .reduceMotion, .increaseContrast])
            #expect(
              result
                == .applied(
                  following: [.appearance, .languages, .hour24, .fontScale],
                  unsupported: GuestHostState.Item.accessibility))
          })
      }
      #expect(attempts.withLock { $0 } == 2)
    }

    @Test func aStoppedAccessibilityItemIsHeldNotUnsupported() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "host.state", "increaseContrast": true])
          try guest.reply(
            #"{"v":1,"ok":true,"held":["increaseContrast"],"following":["appearance","#
              + #""hour24","fontScale","languages","reduceMotion"]}"#)
        },
        test: { client in
          let result = try await client.setHostState(GuestHostState(increaseContrast: true))
          var following = HostStateFollowing(off: [])
          following.received(result, resumed: [:])
          #expect(following.held == [.increaseContrast])
          #expect(following.unsupported.isEmpty)
          #expect(following.isOn(.reduceMotion))
        })
    }

    @Test func rejectsGuestErrorsAndMalformedReplies() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "host.state"])
          try guest.reply(#"{"v":1,"ok":false,"error":"Android refused languages"}"#)
        },
        test: { client in
          await expectError(GuestError.rejected("Android refused languages")) {
            _ = try await client.setHostState(GuestHostState())
          }
        })

      for reply in [#"{"v":2,"ok":true,"following":[]}"#, #"{"v":1,"ok":true}"#] {
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "host.state"])
            try guest.reply(reply)
          },
          test: { client in
            await expectError(GuestError.invalidReply) {
              _ = try await client.setHostState(GuestHostState())
            }
          })
      }
    }

    @Test func sessionAsksAnOlderGuestOnce() async throws {
      let attempts = Mutex(0)
      var savedSession: GuestHostStateSession?
      try await withGuest(
        script: { guest in
          attempts.withLock { $0 += 1 }
          try guest.expectRequest(["v": 1, "op": "host.state", "appearance": "light"])
          try guest.reply(unknown)
        },
        test: { client in
          let session = GuestHostStateSession(guest: client)
          savedSession = session
          let first = try await beforeDeadline(.seconds(10)) {
            await session.sync(GuestHostState(appearance: .light))
          }
          #expect(first == .unsupported)
          #expect(await session.isSupported == false)
        })
      // The socket is gone, so this must not try to connect.
      let second = await savedSession?.sync(GuestHostState(appearance: .dark))
      #expect(second == .unsupported)
      #expect(attempts.withLock { $0 } == 1)
    }

    @Test func sessionReportsARefusalAndKeepsTrying() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "host.state"])
          try guest.reply(#"{"v":1,"ok":false,"error":"Android refused appearance"}"#)
        },
        test: { client in
          let session = GuestHostStateSession(guest: client)
          let result = try await beforeDeadline(.seconds(10)) {
            await session.sync(GuestHostState())
          }
          #expect(result == .rejected("Android refused appearance"))
          #expect(await session.isSupported)
        })
    }

    @Test func sessionGivesUpOnASilentGuestForNow() async throws {
      let deadline = ManualDeadline()
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "host.state"])
          deadline.fire()
          try guest.waitForClose()
        },
        test: { client in
          let session = GuestHostStateSession(guest: client)
          let result = try await bounded {
            await QueueDeadline.$schedule.withValue(deadline.schedule) {
              await session.sync(GuestHostState(), timeout: .milliseconds(200))
            }
          }
          #expect(result == nil)
          #expect(await session.isSupported)
        })
      #expect(deadline.limit == .milliseconds(200))
    }

    @Test func guestReportTurnsHeldItemsOff() {
      var following = HostStateFollowing(off: [])
      following.received(.applied(following: [.appearance, .hour24]), resumed: [:])
      #expect(following.held == [.languages, .fontScale, .reduceMotion, .increaseContrast])
      #expect(following.isOn(.appearance))
      #expect(!following.isOn(.languages))
      following.disconnected()
      #expect(following.isOn(.languages))
    }

    @Test func turningAnItemOnAsksToResumeUntilAnswered() {
      var following = HostStateFollowing(off: [])
      following.received(.applied(following: []), resumed: [:])
      following.set(.languages, on: true)
      #expect(following.isOn(.languages))
      #expect(following.pendingResume == [.languages])
      following.received(.unsupported, resumed: following.resume)
      #expect(following.pendingResume == [.languages])
      following.received(.applied(following: [.languages]), resumed: following.resume)
      #expect(following.pendingResume.isEmpty)
      #expect(following.isOn(.languages))
    }

    @Test func anOlderReplyDoesNotUndoANewerSwitch() {
      var following = HostStateFollowing(off: [])
      // Switched on while a request without the resume was on its way.
      following.set(.appearance, on: true)
      following.received(.applied(following: []), resumed: [:])
      #expect(following.isOn(.appearance))
      #expect(following.pendingResume == [.appearance])
    }

    @Test func aRefusalDropsTheResumeSoItIsNotRepeated() {
      var following = HostStateFollowing(pendingResume: [.fontScale])
      following.received(.rejected("Android refused hour24"), resumed: following.resume)
      #expect(following.pendingResume.isEmpty)
    }

    @Test func switchedOffItemsAreNeitherSentNorResumed() {
      var following = HostStateFollowing(off: [])
      following.set(.languages, on: true)
      following.set(.languages, on: false)
      following.set(.hour24, on: false)
      #expect(following.pendingResume.isEmpty)
      #expect(!following.isOn(.languages))
      let state = GuestHostState(
        appearance: .dark, languages: ["en-AU"], hour24: true, fontScale: 1.0)
      #expect(following.outgoing(state) == GuestHostState(appearance: .dark, fontScale: 1.0))
    }

    @Test func motionAndContrastStartOn() {
      let following = HostStateFollowing()
      #expect(following.isOn(.reduceMotion))
      #expect(following.isOn(.increaseContrast))
      var off = following
      off.set(.reduceMotion, on: false)
      off.set(.increaseContrast, on: false)
      let state = GuestHostState(reduceMotion: true, increaseContrast: true)
      #expect(following.outgoing(state) == state)
      #expect(off.outgoing(state) == GuestHostState())
    }

    @Test func languagesAndTheTimeFormatAreOptIn() {
      let following = HostStateFollowing()
      #expect(following.isOn(.appearance))
      #expect(following.isOn(.fontScale))
      #expect(!following.isOn(.languages))
      #expect(!following.isOn(.hour24))
      let state = GuestHostState(
        appearance: .dark, languages: ["en-AU"], hour24: true, fontScale: 1.0)
      #expect(following.outgoing(state) == GuestHostState(appearance: .dark, fontScale: 1.0))
    }

    @Test func eachInstanceKeepsItsOwnSwitches() throws {
      let suite = "host-state-\(UUID().uuidString)"
      let defaults = try #require(testDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let store = HostStateStore(defaults: defaults)
      let (one, two) = (UUID(), UUID())
      var first = store[one]
      first.set(.languages, on: true)
      first.set(.appearance, on: false)
      first.set(.reduceMotion, on: false)
      store[one] = first
      let reopened = HostStateStore(defaults: defaults)
      #expect(reopened[one].isOn(.languages))
      #expect(!reopened[one].isOn(.appearance))
      #expect(!reopened[one].isOn(.reduceMotion))
      #expect(reopened[one].isOn(.increaseContrast))
      #expect(reopened[one].pendingResume == [.languages])
      #expect(reopened[two] == HostStateFollowing())
    }

    @Test func languageTagsTakeTheMacsRegionWithoutChangingLanguage() {
      func tags(_ preferred: [String], _ region: String?) -> [String] {
        GuestHostState.languageTags(preferred: preferred, region: region)
      }
      #expect(tags(["en-AU", "fr-FR"], "AU") == ["en-AU", "fr-FR"])
      #expect(tags(["en-US", "de-DE"], "DE") == ["en-US-u-rg-dezzzz", "de-DE"])
      #expect(tags(["zh-Hans", "fr"], "AU") == ["zh-Hans-AU", "fr-AU"])
      #expect(tags(["zh-Hant-HK"], "HK") == ["zh-Hant-HK"])
      #expect(tags(["es-419"], "MX") == ["es-419-u-rg-mxzzzz"])
      #expect(tags(["ja-u-ca-japanese"], "US") == ["ja-u-ca-japanese"])
      #expect(tags(["en", "en-AU"], "AU") == ["en-AU"])
      #expect(tags(["en-GB"], nil) == ["en-GB"])
      #expect(tags(["en"], "001") == ["en"])
      #expect(tags([], "AU") == [])
    }

    @Test func readsTheClockFormatFromTheHourPattern() {
      #expect(GuestHostState.uses24Hour(pattern: "HH"))
      #expect(GuestHostState.uses24Hour(pattern: "HH 'Uhr'"))
      #expect(!GuestHostState.uses24Hour(pattern: "h a"))
      #expect(!GuestHostState.uses24Hour(pattern: "a h時"))
    }

    @Test func textSizesAreAndroidsFirstFourSteps() {
      #expect(HostTextSize.allCases.map(\.fontScale) == [0.85, 1.0, 1.15, 1.3])
    }
  }
#endif
