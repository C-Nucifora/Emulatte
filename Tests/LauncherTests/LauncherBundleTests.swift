// Unbundled launchers can load the checkout's notices in SwiftPM debug builds.
#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import Foundation
  import Testing

  @testable import AppLaunchers

  extension LauncherFiles {
    @Suite("Launcher bundles")
    struct LauncherBundleTests {
      @Test func aSecondActivityCanRefreshBothPinnedIcons() throws {
        let read = notes()
        let edit = LauncherApp(
          owner: read.owner, package: read.package, activity: ".Edit", label: "Edit",
          versionCode: read.versionCode)
        let png = try drawPNG(128) { context, rect in
          context.setFillColor(red: 0, green: 0.5, blue: 1, alpha: 1)
          context.fill(rect)
        }
        let fresh = try LauncherIcon.icns(AndroidIcon(png: png, adaptive: true))
        try withFolder { root in
          let first = try make(in: root, read, icns: Data("old".utf8))
          let second = try make(in: root, edit)
          var pending = PendingLauncherIcons([read, edit])
          for (app, icon) in [(read, nil), (edit, fresh)] {
            for target in pending.ready(app, hasIcon: icon != nil) {
              _ = try make(in: root, target, icns: icon)
            }
          }
          for launcher in [first, second] {
            let icon = launcher.url.appending(path: "Contents/Resources/AppIcon.icns")
            let contents = try Data(contentsOf: icon)
            #expect(contents == fresh)
          }
        }
      }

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

      @Test(arguments: [("K", "\u{212A}"), ("Café", "Cafe\u{301}")])
      func removingOneActivityKeepsItsEquivalentSibling(first: String, second: String) throws {
        try withFolder { root in
          let package = "com.example.notes"
          let original = LauncherApp(owner: owner, package: package, activity: first, label: "Notes")
          let sibling = LauncherApp(owner: owner, package: package, activity: second, label: "Notes")
          let a = try make(in: root, original).url
          let b = try make(in: root, sibling).url
          #expect(a != b)
          let stored = try #require(try propertyList(b)["PlayerActivity"] as? String)
          #expect(stored.utf8.elementsEqual(sibling.activity.utf8))
          #expect(AppLauncher.installed(in: root).activities(of: owner)[package]?.count == 2)
          try AppLauncher.remove(owner: owner, package: package, activity: "." + first, in: root)
          #expect(!FileManager.default.fileExists(atPath: a.path))
          #expect(try !make(in: root, sibling).changed)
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

      /// A launcher as Emulatte made it before launchers belonged to an instance.
      private func plant(
        _ app: URL, key: String, instance: String? = nil, program: Bool = true
      ) throws {
        let files = FileManager.default
        let programs = app.appending(path: "Contents/MacOS")
        try files.createDirectory(at: programs, withIntermediateDirectories: true)
        let executable = programs.appending(path: "PlayerLauncher")
        if program {
          try Data().write(to: executable)
        } else {
          try files.createDirectory(at: executable, withIntermediateDirectories: false)
        }
        var info = [
          "CFBundleIdentifier": LauncherApp.bundleID(forKey: key), "PlayerPackage": "com.example.old",
          "PlayerActivity": "com.example.old.Main",
        ]
        info[AppLauncher.instanceKey] = instance
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
          .write(to: app.appending(path: "Contents/Info.plist"))
      }

      private func oldKey() throws -> String {
        try LauncherIdentity(owner: nil, package: "com.example.old", activity: ".Main").key
      }

      @Test func onlyLaunchersWithoutAnInstanceAreSwept() throws {
        try withFolder { root in
          let files = FileManager.default
          let kept = try make(in: root).url
          let key = try oldKey()
          let old = root.appending(path: "\(key)/Old.app")
          try plant(old, key: key)
          try Data().write(to: old.deletingLastPathComponent().appending(path: ".DS_Store"))
          var forgotten: [String] = []
          let sweep = AppLauncher.trashUnbound(in: root) { forgotten += [$0, $1] }
          #expect(forgotten == [LauncherApp.bundleID(forKey: key), "com.example.old/com.example.old.Main"])
          #expect(sweep.removed.map(\.lastPathComponent) == ["Old.app"])
          #expect(sweep.left.isEmpty)
          #expect(!files.fileExists(atPath: old.deletingLastPathComponent().path))
          #expect(files.fileExists(atPath: kept.path))
        }
      }

      /// Remove All Data stops the work after the launcher at hand.
      @Test func aStoppedSweepOrRepairLeavesTheRest() throws {
        try withFolder { root in
          let key = try oldKey()
          let old = root.appending(path: "\(key)/Old.app")
          try plant(old, key: key)
          var wanted = true
          let forget: (String, String) throws -> Void = { _, _ in wanted = false }
          let sweep = AppLauncher.trashUnbound(in: root, isWanted: { wanted }, forget: forget)
          #expect(sweep.removed.isEmpty && FileManager.default.fileExists(atPath: old.path))
          _ = AppLauncher.trashUnbound(in: root, isWanted: { false }) { _, _ in
            Issue.record("Forgot a launcher after the stop")
          }
        }
        try withFolder { root in
          _ = try make(in: root)
          var asked = 0
          let changed = try AppLauncher.repairAll(
            in: root, executable: TestProgram.impostor.get(),
            isWanted: {
              asked += 1
              return false
            })
          #expect(changed.isEmpty && asked == 1)
        }
      }

      enum Impostor: CaseIterable { case link, otherFolder, damaged, folderAsProgram, linkedRoot }

      @Test(arguments: Impostor.allCases)
      func theSweepLeavesAnythingElseAlone(_ impostor: Impostor) throws {
        try withFolder { base in
          let files = FileManager.default
          var root = base.appending(path: "Launchers")
          try files.createDirectory(at: root, withIntermediateDirectories: false)
          let key = try oldKey()
          let app: URL
          switch impostor {
          case .link:
            // Its folder has the right name, and is somebody else's.
            app = base.appending(path: "Outside/\(key)/Old.app")
            try plant(app, key: key)
            try files.createSymbolicLink(
              at: root.appending(path: key), withDestinationURL: app.deletingLastPathComponent())
          case .otherFolder:
            app = root.appending(path: "Mine/Old.app")
            try plant(app, key: "Mine")
          case .damaged:
            app = try make(in: root).url
            var info = try propertyList(app)
            info[AppLauncher.instanceKey] = nil
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
              .write(to: app.appending(path: "Contents/Info.plist"))
          case .folderAsProgram:
            app = root.appending(path: "\(key)/Old.app")
            try plant(app, key: key, program: false)
          case .linkedRoot:
            app = root.appending(path: "\(key)/Old.app")
            try plant(app, key: key)
            root = base.appending(path: "Link")
            try files.createSymbolicLink(
              at: root, withDestinationURL: base.appending(path: "Launchers"))
          }
          let sweep = AppLauncher.trashUnbound(in: root) { bundle, _ in
            Issue.record("Forgot \(bundle)")
          }
          #expect(sweep.removed.isEmpty)
          #expect(sweep.left.count == (impostor == .linkedRoot ? 0 : 1))
          #expect(files.fileExists(atPath: app.path))
        }
      }

      @Test func anAutomaticLauncherNeverTakesAPlaceTooMany() throws {
        try withFolder { root in
          for number in 0..<LauncherAllowance.total - 1 {
            let key = String(repeating: "0", count: 32 - String(number).count) + String(number)
            try FileManager.default.createDirectory(
              at: root.appending(path: "\(key)/App.app"), withIntermediateDirectories: true)
          }
          let program = try TestProgram.genuine.get()
          func add(_ package: String, isAutomatic: Bool) throws -> Bool {
            try AppLauncher.make(
              in: root, executable: program, app: notes(package: package), icns: nil,
              isAutomatic: isAutomatic
            ).changed
          }
          // The person opens an app after the list was counted.
          try #expect(add("com.example.opened", isAutomatic: false))
          #expect(throws: AppLauncherError.noRoom) {
            try add("com.example.listed", isAutomatic: true)
          }
          #expect(AppLauncher.installed(in: root).total == LauncherAllowance.total)
          // One that is there can still be checked, and a person can always open an app.
          try #expect(!add("com.example.opened", isAutomatic: true))
          try #expect(add("com.example.listed", isAutomatic: false))
        }
      }

      @Test func aCopyIsNotTheInstalledLauncher() throws {
        try withFolder { base in
          let root = base.appending(path: "Launchers")
          let app = try make(in: root).url
          let copy = base.appending(path: "Desktop/Notes.app")
          try FileManager.default.createDirectory(
            at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
          try FileManager.default.copyItem(at: app, to: copy)
          func isInPlace(_ url: URL, in directory: URL) -> Bool {
            AppLauncher.isInPlace(
              url, owner: owner, package: "com.example.notes", activity: ".MainActivity",
              in: directory)
          }
          #expect(isInPlace(app, in: root))
          #expect(!isInPlace(copy, in: root))
          // As on another Mac account, where the launchers are elsewhere.
          #expect(!isInPlace(app, in: base.appending(path: "Other")))
        }
      }

      @Test func aDuplicateInTheFinderIsNotRemovedWithTheOriginal() throws {
        try withFolder { root in
          let files = FileManager.default
          let app = try make(in: root).url
          let copy = app.deletingLastPathComponent().appending(path: "Notes copy.app")
          try files.copyItem(at: app, to: copy)
          func trash(_ opened: OpenedBundle, isCurrent: Bool = true) throws -> AppLauncher.Removed {
            try AppLauncher.trash(
              opened, owner: owner, package: "com.example.notes", activity: ".MainActivity",
              in: root, isCurrent: { isCurrent })
          }
          let duplicate = try #require(OpenedBundle(copy))
          let original = try #require(OpenedBundle(app))
          let first = try trash(duplicate)
          #expect(!first.isLast)
          #expect(!files.fileExists(atPath: copy.path) && files.fileExists(atPath: app.path))
          // The instance came back while the question was open.
          #expect(throws: AppLauncherError.changed) { try trash(original, isCurrent: false) }
          #expect(files.fileExists(atPath: app.path))
          // The same for the clean-up that nobody asked for.
          #expect(throws: CancellationError.self) {
            _ = try AppLauncher.trash(
              owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root,
              isCurrent: { false })
          }
          #expect(files.fileExists(atPath: app.path))
          let second = try trash(original)
          #expect(second.isLast)
          #expect(!files.fileExists(atPath: app.deletingLastPathComponent().path))
        }
      }

      @Test func removingAnInstanceTakesDuplicatesButNothingElse() throws {
        try withFolder { root in
          let files = FileManager.default
          let app = try make(in: root).url
          let folder = app.deletingLastPathComponent()
          try files.copyItem(at: app, to: folder.appending(path: "Notes copy.app"))
          try Data("mine".utf8).write(to: folder.appending(path: "Keep.txt"))
          _ = try AppLauncher.trash(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          #expect(try files.contentsOfDirectory(atPath: folder.path) == ["Keep.txt"])
        }
      }

      @Test func aNewLauncherAtTheOldPathIsNotRemoved() throws {
        try withFolder { base in
          let files = FileManager.default
          let root = base.appending(path: "Launchers")
          let app = try make(in: root).url
          let opened = try #require(OpenedBundle(app))
          try files.moveItem(at: app, to: base.appending(path: "Moved.app"))
          #expect(try make(in: root).url.lastPathComponent == app.lastPathComponent)
          #expect(throws: AppLauncherError.changed) {
            _ = try AppLauncher.trash(
              opened, owner: owner, package: "com.example.notes", activity: ".MainActivity",
              in: root, isCurrent: { true })
          }
          #expect(files.fileExists(atPath: app.path))
        }
      }

      @Test func removalKeepsAFolderWithTheFindersName() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let inside = app.deletingLastPathComponent().appending(path: ".DS_Store/mine.txt")
          try FileManager.default.createDirectory(
            at: inside.deletingLastPathComponent(), withIntermediateDirectories: false)
          try Data("mine".utf8).write(to: inside)
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          #expect(!FileManager.default.fileExists(atPath: app.path))
          try #expect(Data(contentsOf: inside) == Data("mine".utf8))
        }
      }

      @Test func anInterruptedSweepCanTryAgain() throws {
        try withFolder { root in
          let key = try oldKey()
          let old = root.appending(path: "\(key)/Old.app")
          try plant(old, key: key)
          let failed = AppLauncher.trashUnbound(in: root) { _, _ in
            throw CocoaError(.fileWriteNoPermission)
          }
          #expect(failed.removed.isEmpty && failed.left.map(\.lastPathComponent) == [key])
          #expect(FileManager.default.fileExists(atPath: old.path))
          #expect(AppLauncher.trashUnbound(in: root) { _, _ in }.removed.count == 1)
        }
      }

      @Test func everyBundleOnDiskCounts() throws {
        try withFolder { root in
          _ = try make(in: root)
          let damaged = try make(in: root, notes(package: "com.example.other")).url
          try Data().write(to: damaged.appending(path: "Contents/Info.plist"))
          let installed = AppLauncher.installed(in: root)
          #expect(installed.total == 2)
          #expect(installed.activities(of: owner).keys.sorted() == ["com.example.notes"])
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
