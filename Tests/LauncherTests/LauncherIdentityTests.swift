#if os(macOS)
  import Foundation
  import Testing

  @testable import AppLaunchers

  @Suite("Per-app launcher identity")
  struct LauncherIdentityTests {
    @Test(arguments: ["MainActivity", ".MainActivity", "com.example.notes.MainActivity"])
    func activitySpellingsKeepTheExistingLauncher(activity: String) throws {
      let identity = try LauncherIdentity(package: "com.example.notes", activity: activity)
      #expect(identity.activity == "com.example.notes.MainActivity")
      // Keep the folder and Dock identity stable across releases.
      #expect(identity.key == "d991893e04cf31da85ace330298295c1")
      #expect(
        identity.bundleIdentifier
          == "org.local.emulatte.launcher.hd991893e04cf31da85ace330298295c1")
    }

    @Test(arguments: [
      ("com.example.notes", ".ComposeActivity"),
      ("com.example.other", "com.example.notes.MainActivity"),
    ])
    func distinctComponentsGetSeparateLaunchers(package: String, activity: String) throws {
      let notes = try LauncherIdentity(package: "com.example.notes", activity: ".MainActivity")
      let other = try LauncherIdentity(package: package, activity: activity)
      #expect(other.key != notes.key)
      #expect(other.bundleIdentifier != notes.bundleIdentifier)
    }

    @Test(arguments: ["", "com..notes", "com.1notes", "com.example/notes"])
    func rejectsInvalidPackages(package: String) {
      #expect(throws: AppLauncherError.invalidPackage(package)) {
        try LauncherIdentity(package: package, activity: ".MainActivity")
      }
    }

    @Test(arguments: ["", ".Main.", "ui..Main", ".Main/Notes"])
    func rejectsInvalidActivities(activity: String) {
      #expect(throws: AppLauncherError.invalidActivity(activity)) {
        try LauncherIdentity(package: "com.example.notes", activity: activity)
      }
    }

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

    @Test func longLabelsLeaveRoomForTheExtensionWithoutSplittingEmoji() {
      // The full label fits in 255 bytes, but adding ".app" would put it over.
      let prefix = String(repeating: "文", count: 81)
      let name = LauncherName.display(prefix + "👩‍💻")
      #expect(LauncherName.file(name) == prefix + ".app")
    }

    // Unbundled launchers can load the checkout's notices in SwiftPM debug builds.
    #if DEBUG && SWIFT_PACKAGE
      @Test func changingTheLabelUpdatesThePlistInTheSameFolder() throws {
        try withLauncher { root, original in
          let before = try metadata(of: original)
          let identifier = try #require(before["CFBundleIdentifier"] as? String)
          let renamed = try makeLauncher(in: root, label: "Work/Notes\n& Ideas")
          #expect(renamed.deletingLastPathComponent() == original.deletingLastPathComponent())
          #expect(renamed.lastPathComponent == "Work-Notes & Ideas.app")
          #expect(!FileManager.default.fileExists(atPath: original.path))

          let info = try metadata(of: renamed)
          #expect(info["CFBundleIdentifier"] as? String == identifier)
          #expect(info["PlayerPackage"] as? String == "com.example.notes")
          #expect(info["PlayerActivity"] as? String == "com.example.notes.MainActivity")
          #expect(info["PlayerLabel"] as? String == "Work/Notes & Ideas")
          #expect(info["CFBundleDisplayName"] as? String == "Work/Notes & Ideas")
        }
      }

      @Test func malformedLauncherMetadataPreventsReplacement() throws {
        try withLauncher { root, app in
          var info = try metadata(of: app)
          info["PlayerActivity"] = 42
          let damaged = try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
          let plist = app.appending(path: "Contents/Info.plist")
          try damaged.write(to: plist)

          #expect(throws: AppLauncherError.occupied(app)) {
            try makeLauncher(in: root, label: "Notes")
          }
          #expect(try Data(contentsOf: plist) == damaged)
        }
      }
    #endif
  }

  #if DEBUG && SWIFT_PACKAGE
    private func withLauncher(_ test: (URL, URL) throws -> Void) throws {
      let files = FileManager.default
      let root = files.temporaryDirectory.appending(
        path: "Emulatte-\(UUID().uuidString)", directoryHint: .isDirectory)
      try files.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer {
        do { try files.removeItem(at: root) } catch { Issue.record(error) }
      }
      try test(root, makeLauncher(in: root, label: "Notes"))
    }

    private func makeLauncher(in root: URL, label: String) throws -> URL {
      // The generator only copies and signs this small Mach-O. It never runs it.
      try AppLauncher.make(
        in: root, executable: URL(filePath: "/usr/bin/true"), package: "com.example.notes",
        activity: ".MainActivity", label: label, iconPNG: nil)
    }

    private func metadata(of app: URL) throws -> [String: Any] {
      let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
      let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
      return try #require(plist as? [String: Any])
    }
  #endif
#endif
