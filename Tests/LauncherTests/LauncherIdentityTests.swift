#if canImport(AppLaunchers)
  import Foundation
  import Testing

  @testable import AppLaunchers

  @Suite("Per-app launcher identity")
  struct LauncherIdentityTests {
    private let owner = LauncherOwner.instance(
      UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!)

    #if canImport(CryptoKit)
    @Test(arguments: ["MainActivity", ".MainActivity", "com.example.notes.MainActivity"])
    func activitySpellingsKeepTheExistingLauncher(activity: String) throws {
      let identity = try LauncherIdentity(owner: owner, package: "com.example.notes", activity: activity)
      #expect(identity.activity == "com.example.notes.MainActivity")
      // Keep the folder and Dock identity stable across releases.
      #expect(identity.key == "0540b911bdbec860a1678c5b0016b623")
      #expect(
        identity.bundleIdentifier
          == "org.local.emulatte.launcher.h0540b911bdbec860a1678c5b0016b623")
    }

    @Test(arguments: [
      ("com.example.notes", ".ComposeActivity"),
      ("com.example.other", "com.example.notes.MainActivity"),
    ])
    func distinctComponentsGetSeparateLaunchers(package: String, activity: String) throws {
      let notes = try LauncherIdentity(owner: owner, package: "com.example.notes", activity: ".MainActivity")
      let other = try LauncherIdentity(owner: owner, package: package, activity: activity)
      #expect(other.key != notes.key)
      #expect(other.bundleIdentifier != notes.bundleIdentifier)
    }

    @Test func theSameAppInAnotherAndroidGetsItsOwnLauncher() throws {
      let owners = [owner, .instance(UUID()), .attached]
      let identities = try owners.map {
        try LauncherIdentity(owner: $0, package: "com.example.notes", activity: ".MainActivity")
      }
      #expect(Set(identities.map(\.key)).count == 3)
      #expect(Set(identities.map(\.bundleIdentifier)).count == 3)
    }

    @Test(arguments: ["", "com..notes", "com.1notes", "com.example/notes"])
    func rejectsInvalidPackages(package: String) {
      #expect(throws: AppLauncherError.invalidPackage(package)) {
        try LauncherIdentity(owner: owner, package: package, activity: ".MainActivity")
      }
    }

    @Test(arguments: ["", ".Main.", "ui..Main", ".Main/Notes"])
    func rejectsInvalidActivities(activity: String) {
      #expect(throws: AppLauncherError.invalidActivity(activity)) {
        try LauncherIdentity(owner: owner, package: "com.example.notes", activity: activity)
      }
    }

    #endif

    @Test(arguments: [
      ("../Work:\n\u{202E}Notes", "-Work- Notes.app"),
      ("Notes/\u{301}Today", "Notes-\u{301}Today.app"),
      ("Dates:\u{301}2026", "Dates-\u{301}2026.app"),
      (".\u{301}", "Android App.app"),
      ("...  ", "Android App.app"),
      ("\t\u{200D}\u{E000}", "Android App.app"),
      ("Café 👩‍💻", "Café 👩‍💻.app"),
    ])
    func labelsProduceOneVisibleFileName(label: String, expected: String) {
      #expect(LauncherName.file(LauncherName.display(label)) == expected)
    }

    @Test func ownersSurviveThePlist() {
      #expect(LauncherOwner(owner.text) == owner)
      #expect(LauncherOwner("attached") == .attached)
      for text in ["", "Attached", "6F9619FF", "/Instances/6F9619FF-8B86-D011-B42D-00C04FC964FF"] {
        #expect(LauncherOwner(text) == nil)
      }
    }

    @Test func theInstanceReplacesTheSuffixForMacApps() {
      var app = LauncherApp(owner: owner, package: "com.example.notes", activity: ".Main", label: "Notes")
      #expect(app.shownName == "Notes")
      app.sharesMacName = true
      #expect(app.shownName == "Notes (Android)")
      app.instanceName = "Work\n\u{202E}phone"
      #expect(app.shownName == "Notes (Work phone)")
      app.instanceName = "\u{200D}"
      #expect(app.shownName == "Notes (Android)")
    }

    @Test func longLabelsLeaveRoomForTheExtensionWithoutSplittingEmoji() {
      // The full label fits in 255 bytes, but adding ".app" would put it over.
      let prefix = String(repeating: "文", count: 81)
      let name = LauncherName.display(prefix + "👩‍💻")
      #expect(LauncherName.file(name) == prefix + ".app")
    }

    @Test func cleaningTextTwiceChangesNothing() {
      // The manager rebuilds a launcher from its own plist, so the second pass
      // has to agree with the first.
      for label in ["../Work:\n\u{202E}Notes", "  e\u{301}  ", String(repeating: "👩‍💻", count: 40)] {
        let once = LauncherName.display(label)
        #expect(LauncherName.display(once) == once)
      }
    }

    @Test(arguments: [
      ("8.4.1-beta (build 9)", 12, "8.4.1-beta (build 9)"),
      ("", 12, "12"), ("\u{202E}\n", 12, "12"), ("", 0, "1"),
    ])
    func versionsAlwaysHaveSomethingToShow(name: String, code: Int64, expected: String) {
      let app = LauncherApp(
        owner: .attached, package: "com.example.notes", activity: ".Main", label: "Notes", versionName: name,
        versionCode: code)
      #expect(app.displayVersion == expected)
    }
  }
#endif
