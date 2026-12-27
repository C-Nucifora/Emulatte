#if os(macOS)
  import Foundation
  import Testing
  import Synchronization

  @testable import PlayerCore

  @Suite("Guest requests", .timeLimit(.minutes(1)))
  struct GuestRequestTests {
    @Test func listReturnsTheSDKAndApps() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "list"])
          try guest.reply(
            #"{"v":1,"ok":true,"sdk":37,"apps":["#
              + #"{"package":"com.example.notes","activity":".Main","label":"Notes","#
              + #""category":7,"versionName":"2.1","versionCode":4294967297,"system":false},"#
              + #"{"package":"com.example.notes","activity":".Scan","label":"Scan"}]}"#)
        },
        test: { client in
          let (sdk, apps, installPrompt) = try await client.list()
          #expect(!installPrompt)
          #expect(sdk == 37)
          let expected = [
            GuestApp(
              package: "com.example.notes", activity: ".Main", label: "Notes",
              category: 7, versionName: "2.1", versionCode: 4_294_967_297, system: false),
            GuestApp(package: "com.example.notes", activity: ".Scan", label: "Scan"),
          ]
          #expect(apps == expected)
        })
    }

    @Test func imageInfoPreservesBuildStringsAndMissingStamps() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "image.info"])
          try guest.reply(
            #"{"v":1,"ok":true,"image":{"revision":"123abc","payloadSHA256":"","stockBuild":"17174557","#
              + #""fingerprint":"aosp/test","release":"17","sdk":"37","type":"userdebug","#
              + #""securityPatch":"2026-09-05"}}"#)
        },
        test: { client in
          let info = try await client.imageInfo()
          let expected = GuestImageInfo(
            revision: "123abc", payloadSHA256: "", stockBuild: "17174557",
            fingerprint: "aosp/test", release: "17", sdk: "37", type: "userdebug",
            securityPatch: "2026-09-05", features: nil)
          #expect(info == expected)
        })
    }

    @Test func imageFeaturesIncludeOnlyReportedWords() async throws {
      let image = #"{"v":1,"ok":true,"image":{"revision":"","payloadSHA256":"","stockBuild":"","#
        + #""fingerprint":"","release":"","sdk":"","type":"","securityPatch":"""#
      let cases: [(String, Set<String>?)] = [
        (#"{"v":1,"ok":false,"error":"unknown operation"}"#, []),
        (image + "}}", []),
        (image + #","features":[]}}"#, []),
        (image + #","features":["external-camera","future"]}}"#, ["external-camera", "future"]),
        // Android gave no answer, so the saved one must stay.
        (#"{"v":1,"ok":false,"error":"Android could not complete the request."}"#, nil),
      ]
      for (reply, expected) in cases {
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "image.info"])
            try guest.reply(reply)
          },
          test: { client in
            let words = try await client.imageFeatures()
            #expect(words == expected)
          })
      }
    }

    @Test func oversizedImageFeaturesNeverEnableAPrefix() async throws {
      try await withGuest(
        script: { guest in
          _ = try guest.request()
          let words = String(repeating: #""vdm","#, count: 256) + #""keyboard""#
          try guest.reply(#"{"v":1,"ok":true,"image":{"features":[\#(words)]}}"#)
        },
        test: { client in
          await expectError(GuestError.replyTooLarge) { _ = try await client.imageFeatures() }
        })
    }

    @Test func malformedFeaturesAreDifferentFromNoAnswer() async throws {
      try await withGuest(
        script: { guest in
          _ = try guest.request()
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) { _ = try await client.imageFeatures() }
        })
    }

    @Test func aLostAnswerSaysNothingAboutTheImage() async throws {
      try await withGuest(
        script: { guest in try guest.expectRequest(["v": 1, "op": "image.info"]) },
        test: { client in
          let features = try await client.imageFeatures()
          #expect(features == nil)
        })
    }

    @Test func aRejectedDisplaySnapshotDoesNotReplaceThePreviousOne() async throws {
      let seen = Mutex<[Int]>([])
      try await withGuest(
        script: { guest in
          _ = try guest.request()
          func snapshot(_ items: String) throws {
            try guest.reply(#"{"v":1,"ok":true,"event":"displays","displays":[\#(items)]}"#)
          }
          try snapshot(#"{"id":1,"port":1,"width":1,"height":1,"rotation":0,"density":160}"#)
          try snapshot(String(repeating: "{},", count: 64) + "{}")
          try snapshot(#"{"id":2,"port":1,"width":1,"height":1,"rotation":0,"density":160}"#)
          try guest.reply(#"{"v":1,"ok":false,"error":"done"}"#)
        },
        test: { client in
          await expectError(GuestError.rejected("done")) {
            try await client.watchDisplays(onFailure: { error in
              #expect(seen.withLock { $0 } == [1])
              #expect(error.localizedDescription == GuestError.replyTooLarge.localizedDescription)
              seen.withLock { $0.append(-1) }
            }) { displays in
              seen.withLock { $0.append(displays.first?.id ?? 0) }
            }
          }
          #expect(seen.withLock { $0 } == [1, -1, 2])
        })
    }

    /// What a window with a connection of its own hears before Android has its display.
    @Test func aRefusedWindowHasNoDisplayYet() async throws {
      let refuse: @Sendable (GuestConnection) throws -> Void = { guest in
        _ = try guest.request()
        try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
      }
      try await withGuest(
        script: refuse,
        test: { client in
          let displays = try await client.displays()
          #expect(displays.isEmpty)
        })
      // The window itself keeps the reason.
      try await withGuest(
        script: refuse,
        test: { client in
          await expectError(GuestError.rejected("unknown operation")) {
            _ = try await client.displayStates()
          }
        })
    }

    @Test func displaysReturnsEveryField() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "displays"])
          try guest.reply(
            #"{"v":1,"ok":true,"displays":["#
              + #"{"id":2,"uniqueID":"local:7","width":2560,"height":1440,"port":1}]}"#)
        },
        test: { client in
          let displays = try await client.displays()
          #expect(displays.count == 1)
          let display = try #require(displays.first)
          #expect(display.uniqueID == "local:7")
          #expect(display.id == 2)
          #expect(display.width == 2560)
          #expect(display.height == 1440)
          #expect(display.port == 1)
        })
    }

    @Test func iconSendsThePackageAndDecodesThePNG() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "icon", "package": "com.example.notes"])
          try guest.reply(#"{"v":1,"ok":true,"png":"iVBORw0KGgoA/w=="}"#)
        },
        test: { client in
          let png = try await client.icon(package: "com.example.notes")
          #expect(png == Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0xff]))
        })
    }

    @Test func sizedIconDecodesTheAdaptiveFlag() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "icon", "package": "com.example.notes", "size": 512,
          ])
          try guest.reply(#"{"v":1,"ok":true,"png":"iVBORw==","adaptive":true}"#)
        },
        test: { client in
          let icon = try await client.icon(package: "com.example.notes", size: 512)
          #expect(icon.png == Data([0x89, 0x50, 0x4e, 0x47]))
          #expect(icon.adaptive)
        })
    }

    @Test func clipboardTextCrossesTheWireInBothDirections() async throws {
      let text = "Grüße 👋\n世界"
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.get"])
          try guest.reply(#"{"v":1,"ok":true,"text":"Grüße 👋\n世界"}"#)
        },
        test: { client in
          let received = try await client.clipboardText()
          #expect(received == text)
        })
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "clipboard.set", "text": text])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in try await client.setClipboardText(text) })
    }

    @Test func launchSendsOnlyTheAppAndDisplay() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "launch", "package": "com.example.notes",
            "activity": "com.example.notes.Main",
            "display": 2,
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          let app = GuestApp(package: "com.example.notes", activity: ".Main", label: "Notes")
          try await client.launch(app, display: 2)
        })
    }

    @Test func onlyAnExplicitLockDenialAllowsLaunchToWaitForUnlock() async throws {
      let app = GuestApp(package: "com.example.notes", activity: ".Main", label: "Notes")
      let cases: [(String, GuestError)] = [
        (#"{"v":1,"ok":false,"code":"locked","error":"Unlock Android."}"#, .locked),
        (#"{"v":1,"ok":false,"error":"Unlock Android."}"#, .rejected("Unlock Android.")),
        (#"{"v":1,"ok":false,"code":"denied","error":"Refused."}"#, .rejected("Refused.")),
      ]
      for (reply, expected) in cases {
        try await withGuest(
          script: { guest in
            try guest.expectRequest([
              "v": 1, "op": "launch", "package": app.package, "activity": app.activity, "display": 2,
            ])
            try guest.reply(reply)
            try guest.waitForClose()
          },
          test: { client in
            await expectError(expected) { try await client.launch(app, display: 2) }
          })
      }
    }
  }
#endif
