// Unbundled launchers can load the checkout's notices in SwiftPM debug builds.
#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import Foundation
  import Testing

  @testable import AppLaunchers

  extension LauncherFiles {
    @Suite("Launcher bundles")
    struct LauncherBundleTests {
      @Test func thePlistDescribesTheAndroidApp() throws {
        try withFolder { root in
          let app = try make(in: root, notes(label: "Work/Notes\n& Ideas"), icns: Data("icon".utf8))
          #expect(app.changed)
          #expect(app.url.lastPathComponent == "Work-Notes & Ideas.app")
          let info = try propertyList(app.url)
          let expected = [
            // Finder ignores the localized name unless this matches the file.
            "CFBundleDisplayName": "Work-Notes & Ideas",
            "CFBundleName": "Work/Notes & Ideas",
            "CFBundleShortVersionString": "8.4",
            "CFBundleVersion": "84",
            "CFBundleIconFile": "AppIcon",
            "LSApplicationCategoryType": "public.app-category.productivity",
            "MDItemKeywords": "Android, com.example.notes",
            "PlayerPackage": "com.example.notes",
            "PlayerInstance": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
            "PlayerActivity": "com.example.notes.MainActivity",
            "PlayerLabel": "Work/Notes & Ideas",
          ]
          for (key, value) in expected { #expect(info[key] as? String == value, "\(key)") }
          #expect(info["LSHasLocalizedDisplayName"] as? Bool == true)
          let strings = try propertyList(app.url, "Contents/Resources/en.lproj/InfoPlist.strings")
          #expect(strings["CFBundleDisplayName"] as? String == "Work/Notes & Ideas")
          try #expect(!make(in: root, notes(label: "Work/Notes\n& Ideas")).changed)
        }
      }

      @Test(arguments: [
        (0, "games"), (1, "music"), (2, "video"), (3, "photography"), (4, "social-networking"),
        (5, "news"), (6, "navigation"), (7, "productivity"), (8, "utilities"), (-1, "utilities"),
        (9000, "utilities"),
      ])
      func androidCategoriesMapToMacOnes(android: Int, mac: String) {
        #expect(AndroidCategory(android: android).macType == "public.app-category." + mac)
      }

      @Test func groupsAreInTitleOrderWithOtherLast() {
        let groups = AndroidCategory.group([(1, -1), (2, 7), (3, 0), (4, 12345), (5, 7)]) { $0.1 }
        #expect(groups.map(\.category) == [.games, .productivity, .other])
        #expect(groups.map { $0.items.map(\.0) } == [[3], [2, 5], [1, 4]])
      }

      @Test func anUpdateKeepsThePathIdentifierAndDockPin() throws {
        try withFolder { root in
          let original = try make(in: root).url
          let identifier = try propertyList(original)["CFBundleIdentifier"] as? String
          // The Dock stores a pin as a bookmark like this one.
          let pin = try original.bookmarkData()
          let updated = try make(
            in: root, notes(label: "Jotter", versionName: "9", versionCode: 90))
          #expect(updated.changed)
          #expect(updated.url.path == original.path)

          let info = try propertyList(updated.url)
          #expect(info["CFBundleIdentifier"] as? String == identifier)
          #expect(info["CFBundleDisplayName"] as? String == "Notes")
          #expect(info["CFBundleShortVersionString"] as? String == "9")
          let strings = try propertyList(
            updated.url, "Contents/Resources/en.lproj/InfoPlist.strings")
          #expect(strings["CFBundleDisplayName"] as? String == "Jotter")
          var stale = false
          let resolved = try URL(
            resolvingBookmarkData: pin, options: [.withoutUI, .withoutMounting],
            bookmarkDataIsStale: &stale)
          #expect(resolved.resolvingSymlinksInPath() == original.resolvingSymlinksInPath())
          #expect(!stale)
        }
      }

      @Test func appsWithTheSameLabelGetSeparateLaunchers() throws {
        try withFolder { root in
          let first = try make(in: root).url
          let second = try make(in: root, notes(package: "com.example.other")).url
          #expect(first != second)
          #expect(first.lastPathComponent == second.lastPathComponent)
          try #expect(
            propertyList(first)["CFBundleIdentifier"] as? String
              != propertyList(second)["CFBundleIdentifier"] as? String)
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          #expect(!FileManager.default.fileExists(atPath: first.path))
          try #expect(!make(in: root, notes(package: "com.example.other")).changed)
        }
      }

      @Test func oneAppInTwoInstancesGetsTwoLaunchers() throws {
        try withFolder { root in
          let first = try make(in: root).url
          var later = AppLauncher.installed(in: root).naming(notes(owner: otherOwner), instance: "Work")
          let second = try make(in: root, later).url
          let info = try propertyList(second)
          #expect(info["CFBundleIdentifier"] as? String
            != (try propertyList(first)["CFBundleIdentifier"] as? String))
          #expect(info["CFBundleName"] as? String == "Notes (Work)")
          #expect(second.lastPathComponent == "Notes.app")
          try #expect(propertyList(first)["CFBundleName"] as? String == "Notes")
          // Android lists the first instance's apps again.
          let again = AppLauncher.installed(in: root).naming(notes(), instance: "Home")
          try #expect(!make(in: root, again).changed)
          // An Emulatte update keeps the name. Renaming the instance changes it.
          let program = try TestProgram.genuine.get()
          #expect(AppLauncher.repairAll(in: root, executable: program).isEmpty)
          later = AppLauncher.installed(in: root).naming(notes(owner: otherOwner), instance: "Office")
          try #expect(make(in: root, later).url.path == second.path)
          try #expect(propertyList(second)["CFBundleName"] as? String == "Notes (Office)")
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          #expect(FileManager.default.fileExists(atPath: second.path))
        }
      }

      @Test func onlyLaunchersWithoutAnInstanceAreSwept() throws {
        try withFolder { root in
          let kept = try make(in: root).url
          let files = FileManager.default
          func plant(_ folder: String, _ identifier: String) throws -> URL {
            let app = root.appending(path: "\(folder)/Notes.app")
            try files.createDirectory(
              at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
            try Data().write(to: app.appending(path: "Contents/MacOS/PlayerLauncher"))
            try PropertyListSerialization.data(
              fromPropertyList: [
                "CFBundleIdentifier": identifier, "PlayerPackage": "notes",
                "PlayerActivity": "notes.Main",
              ], format: .xml, options: 0
            ).write(to: app.appending(path: "Contents/Info.plist"))
            return app
          }
          let key = String(repeating: "a", count: 32)
          let old = try plant(key, "org.local.emulatte.launcher.h" + key)
          let unrelated = try plant("Other", "com.example.unrelated")
          let swept = AppLauncher.trashUnbound(in: root)
          #expect(swept.map(\.bundleID) == ["org.local.emulatte.launcher.h" + key])
          #expect(swept.map(\.appID) == ["notes/notes.Main"])
          #expect(!files.fileExists(atPath: old.deletingLastPathComponent().path))
          for url in [kept, unrelated] { #expect(files.fileExists(atPath: url.path)) }
        }
      }

      @Test func aMissingIconKeepsTheOneTheLauncherHas() throws {
        try withFolder { root in
          let app = try make(in: root, icns: Data("icon".utf8)).url
          try #expect(!make(in: root).changed)
          let icon = app.appending(path: "Contents/Resources/AppIcon.icns")
          try #expect(Data(contentsOf: icon) == Data("icon".utf8))
        }
      }

      @Test func anotherAppInTheWayIsLeftAlone() throws {
        try withFolder { root in
          let app = try make(in: root).url
          var info = try propertyList(app)
          info["CFBundleIdentifier"] = "com.example.unrelated"
          let plist = try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
          try plist.write(to: app.appending(path: "Contents/Info.plist"))

          #expect(throws: AppLauncherError.occupied(app)) { try make(in: root) }
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          try #expect(Data(contentsOf: app.appending(path: "Contents/Info.plist")) == plist)
        }
      }

      @Test func aLinkIsNeverFollowed() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let elsewhere = root.appending(path: "Elsewhere.app")
          try FileManager.default.moveItem(at: app, to: elsewhere)
          try FileManager.default.createSymbolicLink(at: app, withDestinationURL: elsewhere)
          #expect(throws: AppLauncherError.occupied(app)) { try make(in: root) }
        }
      }
    }
  }

  extension LauncherFiles {
    @Suite("Launcher removal")
    struct LauncherLifecycleTests {
      @Test func removalDeletesTheFolderAndReinstallingReusesThePath() throws {
        try withFolder { root in
          let app = try make(in: root).url
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          try #expect(FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
          // Removing it twice is harmless.
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          try #expect(make(in: root).url.path == app.path)
        }
      }

      @Test func removalKeepsFilesEmulatteDidNotMake() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let other = app.deletingLastPathComponent().appending(path: "Keep.txt")
          try Data("mine".utf8).write(to: other)
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          #expect(!FileManager.default.fileExists(atPath: app.path))
          #expect(FileManager.default.fileExists(atPath: other.path))
        }
      }
    }
  }
#endif
