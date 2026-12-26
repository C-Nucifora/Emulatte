#if os(macOS)
  import Foundation
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Guest app management", .timeLimit(.minutes(1)))
  struct GuestAppTests {
    @Test(arguments: ["activities", "permissions"])
    func oversizedAppInfoFailsBeforeDecodingDetails(_ key: String) async throws {
      try await withGuest(
        script: { guest in
          _ = try guest.request()
          let items = String(repeating: "{},", count: 4_096) + "{}"
          try guest.reply(#"{"v":1,"ok":true,"\#(key)":[\#(items)]}"#)
        },
        test: { client in
          await expectError(GuestError.replyTooLarge) {
            _ = try await client.appInfo(package: "com.example.notes")
          }
        })
    }

    @Test(arguments: [true, false], [true, false, nil] as [Bool?])
    func appInfoDecodesOptionalFields(hasStorage: Bool, languages: Bool?) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "app.info", "package": "com.example.notes"])
          let language = languages.map { ",\"languageSettings\":\($0)" } ?? ""
          let storage = hasStorage
            ? #","storage":{"appBytes":4294967297,"dataBytes":100,"cacheBytes":40}"# : ""
          try guest.reply(
            """
            {"v":1,"ok":true,"label":"Notes","versionName":"2.1","versionCode":4294967297,
             "installed":1700000000500,"updated":1800000000000,"targetSdk":37,"minSdk":26,
             "system":false,"enabled":true,"activities":[{"activity":".Main","label":"Write"}],
             "permissions":[{"name":"camera","granted":true},{"name":"audio","granted":false}]
             \(language)\(storage)}
            """)
        },
        test: { client in
          let info = try await client.appInfo(package: "com.example.notes")
          #expect(info.label == "Notes")
          #expect(info.versionName == "2.1")
          #expect(info.versionCode == 4_294_967_297)
          #expect(info.installed == Date(timeIntervalSince1970: 1_700_000_000.5))
          #expect(info.updated == Date(timeIntervalSince1970: 1_800_000_000))
          #expect(info.targetSdk == 37)
          #expect(info.minSdk == 26)
          #expect(!info.system)
          #expect(info.enabled)
          #expect(info.languageSettings == languages)
          #expect(info.activities.first?.activity == ".Main")
          #expect(info.activities.first?.label == "Write")
          #expect(info.permissions.map(\.name) == ["camera", "audio"])
          #expect(info.permissions.map(\.granted) == [true, false])
          if hasStorage {
            let storage = try #require(info.storage)
            #expect(storage.appBytes == 4_294_967_297)
            #expect(storage.dataBytes == 100)
            #expect(storage.cacheBytes == 40)
          } else {
            #expect(info.storage == nil)
          }
        })
    }

    @Test func sendsOnlyTheFieldsEachActionNeeds() async throws {
      let package = "com.example.notes"
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "app.stop", "package": package])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { try await $0.forceStop(package: package) })
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "uninstall", "package": package])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { try await $0.uninstall(package: package) })
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "app.settings", "package": package, "display": 2,
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { try await $0.openAppSettings(package: package, display: 2) })
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "app.clear.request", "package": package, "display": 0,
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { try await $0.requestClearData(package: package, display: 0) })
    }

    @Test func opensOnlyThisAppsLanguageSettingsOnDisplayZero() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "app.settings", "package": "com.example.notes", "display": 0,
            "page": "language",
          ])
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { try await $0.openAppLanguage(package: "com.example.notes", display: 0) })
    }

    @Test func opensEachSettingsPage() async throws {
      let names = [
        "wifi", "apps", "notifications", "display", "languages", "datetime", "storage",
        "accessibility", "about",
      ]
      #expect(Set(GuestSettingsPage.allCases.map(\.rawValue)) == Set(names))
      for name in names {
        let page = try #require(GuestSettingsPage(rawValue: name))
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "settings.open", "page": name, "display": 3])
            try guest.reply(#"{"v":1,"ok":true}"#)
          },
          test: { try await $0.openSettings(page, display: 3) })
      }
    }

    @Test func mapsUninstallErrorsAndRecognizesOlderGuests() async throws {
      let cases: [(String, any Error)] = [
        (#"{"v":1,"ok":false,"code":"locked","error":"Unlock."}"#, GuestError.locked),
        (#"{"v":1,"ok":false,"code":"not_installed","error":"Gone."}"#, GuestAppError.notInstalled),
        (#"{"v":1,"ok":false,"code":"refused","error":"System."}"#, GuestAppError.refused("System.")),
        (#"{"v":1,"ok":false,"code":"cancelled","error":"Back."}"#, GuestAppError.cancelled),
        (#"{"v":1,"ok":false,"error":"unknown operation"}"#, GuestAppError.unsupported),
        (#"{"v":1,"ok":false,"error":"Unlock."}"#, GuestError.rejected("Unlock.")),
        (#"{"v":2,"ok":true}"#, GuestError.invalidReply),
      ]
      for (reply, expected) in cases {
        try await withGuest(
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "uninstall", "package": "com.example.notes"])
            try guest.reply(reply)
          },
          test: { client in
            await expectError(expected) { try await client.uninstall(package: "com.example.notes") }
          })
      }
    }

    @Test func droppedUninstallReplyLeavesTheResultUnknown() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "uninstall", "package": "com.example.notes"])
        },
        test: { client in
          await expectError(GuestAppError.uninstallUnconfirmed) {
            try await client.uninstall(package: "com.example.notes")
          }
        })
    }

    @Test func cancellingUninstallClosesThePromptConnection() async throws {
      let (received, signal) = AsyncStream.makeStream(of: Void.self)
      try await withGuest(
        script: { guest in
          defer { signal.finish() }
          try guest.expectRequest(["v": 1, "op": "uninstall", "package": "com.example.notes"])
          signal.yield()
          try guest.waitForClose()
        },
        test: { client in
          let call = Task {
            defer { signal.finish() }
            try await client.uninstall(package: "com.example.notes")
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
  }
#endif
