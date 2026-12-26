#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import Foundation
  import Testing

  @testable import AppLaunchers

  @Suite("Mac app names")
  struct MacAppNamesTests {
    @Test(arguments: [
      ("Notes", "Notes", true), ("Notes", "NOTES", true), ("Notes.app", "Notes", true),
      ("Notes", "Ｎｏｔｅｓ", true), ("Cafe\u{301}", "Caf\u{E9}", true), ("Café", "Cafe", false),
      ("Notes", " Notes\n", true), ("Notes", "Notes 2", false), ("Notes", "Note", false),
    ])
    func caseAndWidthDoNotMatter(mac: String, android: String, same: Bool) {
      #expect(MacAppNames([mac]).contains(android) == same)
      #expect(!MacAppNames.none.contains(android))
    }

    @Test(arguments: [
      ("/Applications/Notes.app", true),
      ("/Users/me/Downloads/Notes.app", true),
      ("/Users/me/Applications/Emulatte/ab12/Notes.app", false),
      ("/Users/me/Applications/Emulatte Tools/Notes.app", true),
      ("/Applications/Big.app/Contents/Helpers/Notes.app", false),
      ("/Users/me/.Trash/Notes.app", false),
      ("/System/Library/CoreServices/Finder.app", true),
      ("/System/Library/CoreServices/Applications/Screen Sharing.app", true),
      ("/System/Library/CoreServices/Dictation.app", false),
      ("/Library/Image Capture/Support/Notes.app", false),
      ("/Users/me/Library/Application Support/Games/Chess.app", true),
      ("/Users/me/Library/Developer/CoreSimulator/Devices/1/Notes.app", false),
    ])
    func onlyAppsPeopleOpenByNameCount(path: String, counts: Bool) {
      let launchers = URL(filePath: "/Users/me/Applications/Emulatte", directoryHint: .isDirectory)
      #expect(MacAppNames.isMacApp(path, launchers: launchers) == counts)
    }

    @Test func foldersAreSearchedForAppsButNotForLaunchers() throws {
      try withFolder { root in
        func add(_ path: String, program: String = "Program") throws {
          let folder = root.appending(path: path + "/Contents/MacOS")
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try Data().write(to: folder.appending(path: program))
        }
        try add("Chess.app")
        try add("Maker/Draw.app")
        try add("Maker/Suite/Paint.app")
        try add("Maker/Suite/Old/Attic.app")
        // One that was moved out of the launchers' folder.
        try add("Clock.app", program: "PlayerLauncher")
        var found: [String] = []
        MacAppNames.search([root], launchers: root.appending(path: "Emulatte")) { found.append($0) }
        let names = MacAppNames(found)
        #expect(
          ["Chess", "Draw", "Paint", "Attic", "Clock"].map(names.contains)
            == [true, true, true, false, false])
      }
    }
  }

  extension LauncherFiles {
    @Suite("Launchers that share a name with a Mac app")
    struct SharedNameTests {
      private let mac = MacAppNames(["Notes"])

      private func shown(_ app: URL) throws -> [String?] {
        let strings = try propertyList(app, "Contents/Resources/en.lproj/InfoPlist.strings")
        return try [
          strings["CFBundleDisplayName"] as? String, strings["CFBundleName"] as? String,
          propertyList(app)["CFBundleName"] as? String,
        ]
      }

      @Test func onlyTheShownNameGetsTheSuffix() throws {
        try withFolder { root in
          let app = try make(in: root, notes().compared(with: mac)).url
          try #expect(shown(app) == Array(repeating: "Notes (Android)", count: 3))
          #expect(app.lastPathComponent == "Notes.app")
          let info = try propertyList(app)
          // Finder ignores the localized name unless this matches the file.
          #expect(info["CFBundleDisplayName"] as? String == "Notes")
          #expect(info["PlayerLabel"] as? String == "Notes")
          try #expect(!make(in: root, notes().compared(with: mac)).changed)

          let other = notes(label: "Jotter", package: "com.example.jotter")
          try #expect(
            shown(make(in: root, other.compared(with: mac)).url)
              == Array(repeating: "Jotter", count: 3))
        }
      }

      @Test(arguments: [false, true])
      func aMacAppThatArrivesLaterAddsItForGood(atStart: Bool) throws {
        try withFolder { root in
          let first = try make(in: root, icns: Data("icon".utf8)).url
          let identifier = try propertyList(first)["CFBundleIdentifier"] as? String
          let pin = try first.bookmarkData()
          let program = try TestProgram.genuine.get()
          func look(_ mac: MacAppNames) throws -> Bool {
            guard atStart else {
              return try make(in: root, notes().compared(with: mac)).changed
            }
            return !AppLauncher.repairAll(in: root, executable: program, mac: mac).isEmpty
          }
          try #expect(!look(.none))
          try #expect(look(mac))
          try #expect(shown(first) == Array(repeating: "Notes (Android)", count: 3))
          try #expect(propertyList(first)["CFBundleIdentifier"] as? String == identifier)
          var stale = false
          let resolved = try URL(
            resolvingBookmarkData: pin, options: [.withoutUI, .withoutMounting],
            bookmarkDataIsStale: &stale)
          #expect(resolved.resolvingSymlinksInPath() == first.resolvingSymlinksInPath())
          #expect(!stale)

          // The Mac app goes away again, and then Android updates the app.
          try #expect(!look(mac))
          try #expect(!look(.none))
          try #expect(make(in: root, notes(versionCode: 85)).changed)
          try #expect(shown(first) == Array(repeating: "Notes (Android)", count: 3))
        }
      }

      @Test func theSuffixOutlastsARebuildAndANewLabel() throws {
        try withFolder { root in
          let app = try make(in: root, notes().compared(with: mac)).url
          // An Emulatte update brings another program.
          let changed = try AppLauncher.repairAll(in: root, executable: TestProgram.impostor.get())
          #expect(changed.count == 1)
          try #expect(shown(app) == Array(repeating: "Notes (Android)", count: 3))
          _ = try make(in: root, notes(label: "Jotter").compared(with: mac))
          try #expect(shown(app) == Array(repeating: "Jotter (Android)", count: 3))
        }
      }

      /// A search that was cut short says nothing about the names it didn't reach.
      @Test func anIncompleteSearchLeavesNamesAsTheyAre() throws {
        try withFolder { root in
          let program = try TestProgram.genuine.get()
          let partial = MacAppNames([], isComplete: false)
          let app = try make(in: root, notes().compared(with: partial)).url
          #expect(AppLauncher.repairAll(in: root, executable: program, mac: partial).isEmpty)
          try #expect(shown(app) == Array(repeating: "Notes", count: 3))
          // The next search reaches it.
          #expect(AppLauncher.repairAll(in: root, executable: program, mac: mac).count == 1)
          #expect(AppLauncher.repairAll(in: root, executable: program, mac: partial).isEmpty)
          _ = try make(in: root, notes().compared(with: partial))
          try #expect(shown(app) == Array(repeating: "Notes (Android)", count: 3))
        }
      }

      @Test func reinstallingStartsOver() throws {
        try withFolder { root in
          _ = try make(in: root, notes().compared(with: mac))
          try AppLauncher.remove(
            owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          try #expect(shown(make(in: root).url) == Array(repeating: "Notes", count: 3))
        }
      }
    }
  }
#endif
