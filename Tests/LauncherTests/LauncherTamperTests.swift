#if os(macOS) && DEBUG && SWIFT_PACKAGE
  import Foundation
  import Testing

  @testable import AppLaunchers

  extension LauncherFiles {
    @Suite("Tampered launchers")
    struct LauncherTamperTests {
      enum Change: CaseIterable {
        case executable, icon, environment, library, entitlement, softRuntime, notice, finderFile
      }

      @Test func aReplacedAndSignedExecutableIsRejectedAndRebuilt() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let genuine = try code(of: app)
          try apply(.executable, to: app)
          try #expect(code(of: app) != genuine)

          let rebuilt = try make(in: root)
          #expect(rebuilt.changed)
          #expect(rebuilt.url.path == app.path)
          try #expect(code(of: app) == genuine)
          try #expect(!make(in: root).changed)
        }
      }

      @Test(arguments: Change.allCases)
      func everyChangeIsNoticedAndUndone(change: Change) throws {
        try withFolder { root in
          let icns = Data("icon".utf8)
          let app = try make(in: root, icns: icns).url
          try #expect(!make(in: root, icns: icns).changed)
          try apply(change, to: app)
          try #expect(make(in: root, icns: icns).changed)
          try #expect(!make(in: root, icns: icns).changed)
        }
      }

      @Test func aDamagedPlistPreventsRebuildingAndRemoval() throws {
        try withFolder { root in
          let app = try make(in: root).url
          try Data("junk".utf8).write(to: app.appending(path: "Contents/Info.plist"))
          #expect(throws: LauncherReader.Unreadable.self) { try make(in: root) }
          #expect(throws: LauncherReader.Unreadable.self) {
            try AppLauncher.remove(owner: owner, package: "com.example.notes", activity: ".MainActivity", in: root)
          }
          let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
          #expect(data == Data("junk".utf8))
        }
      }

      @Test(arguments: ["Contents/Resources/LICENSE", "Contents/Resources/AppIcon.icns",
                        "Contents/MacOS/PlayerLauncher"])
      func oversizedFilesAreLeftInPlace(path: String) throws {
        try withFolder { root in
          let app = try make(in: root, icns: Data([1])).url
          let file = app.appending(path: path)
          let handle = try FileHandle(forWritingTo: file)
          try handle.truncate(atOffset: (16 << 20) + 1)
          try handle.close()
          #expect(throws: LauncherReader.Unreadable.self) { try make(in: root) }
          #expect(FileManager.default.fileExists(atPath: file.path))
        }
      }

      @Test func onlyTheGenuineRunningProcessIsRecognized() throws {
        try withFolder { root in
          let app = try make(in: root).url
          // This process is real, but it is not a launcher.
          try #expect(!accepts(getpid(), app, root))
          // Tamper before anything runs. macOS refuses changes inside a bundle
          // for a moment after its program first starts.
          try apply(.executable, to: app)
          try withProcess(app) { impostor in
            try #expect(!accepts(impostor, app, root))
            // Putting the genuine files back must not launder the running process.
            try #expect(make(in: root).changed)
            try #expect(!accepts(impostor, app, root))
          }
          try withProcess(app) { try #expect(accepts($0, app, root)) }
        }
      }

      @Test func aGenuineLauncherInTheWrongFolderIsNotRecognized() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let folder = root.appending(path: String(repeating: "0", count: 32))
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
          let copy = folder.appending(path: app.lastPathComponent)
          try FileManager.default.copyItem(at: app, to: copy)
          try withProcess(copy) { try #expect(!accepts($0, copy, root)) }
          try #expect(
            AppLauncher.repair(copy, in: root, executable: TestProgram.genuine.get()) == nil)
        }
      }

      /// The manager gets the place of a launcher this way. These start without Launch
      /// Services, which therefore can't be what names it.
      @Test func theKernelNamesTheBundle() throws {
        try withFolder { root in
          let app = try make(in: root).url
          try withProcess(app) { process in
            let place = try #require(CodeSignature.place(of: process))
            #expect(
              place.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path)
            try #expect(accepts(process, place, root))
          }
        }
      }

      @Test func anEditedInstanceIsNotBelieved() throws {
        try withFolder { root in
          let app = try make(in: root).url
          var info = try propertyList(app)
          info[AppLauncher.instanceKey] = otherOwner.text
          try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
          try resign(app)
          try withProcess(app) { process in
            try #expect(
              AppLauncher.owner(
                ofProcess: process, launcher: app, in: root,
                executable: TestProgram.genuine.get()) == nil)
          }
        }
      }

      @Test func repairReplacesTheProgramWithoutAndroid() throws {
        try withFolder { root in
          let icns = Data("icon".utf8)
          let app = try make(in: root, icns: icns).url
          let genuine = try code(of: app)
          try apply(.executable, to: app)
          let program = try TestProgram.genuine.get()
          let other = try make(in: root, notes(package: "com.example.other")).url
          let repaired = AppLauncher.repairAll(in: root, executable: program)
          #expect(repaired.map(\.path) == [app.path])
          #expect(FileManager.default.fileExists(atPath: other.path))
          try #expect(code(of: app) == genuine)
          try #expect(!make(in: root, icns: icns).changed)
        }
      }

      @Test func eachScanReadsTheCurrentManagerAtTheSamePath() throws {
        try withFolder { root in
          let files = FileManager.default
          let manager = root.appending(path: "Manager")
          let first = try make(in: root).url
          let second = try make(in: root, notes(package: "com.example.other")).url
          try files.copyItem(at: TestProgram.genuine.get(), to: manager)
          #expect(AppLauncher.repairAll(in: root, executable: manager).isEmpty)

          try files.removeItem(at: manager)
          try files.copyItem(at: TestProgram.impostor.get(), to: manager)
          let changed = AppLauncher.repairAll(in: root, executable: manager)
          #expect(Set(changed.map(\.path)) == [first.path, second.path])
          let updated = try LauncherProgram(contentsOf: manager)
          let requirement = try #require(updated.manager)
          for app in [first, second] {
            try #expect(code(of: app) == updated.code)
            try #expect(propertyList(app)[AppLauncher.managerKey] as? String == requirement)
          }
          #expect(AppLauncher.repairAll(in: root, executable: manager).isEmpty)
        }
      }

      @Test func repairWaitsUntilTheBundleCanBeChanged() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let genuine = try code(of: app)
          try apply(.executable, to: app)
          let program = try TestProgram.genuine.get()
          // Stands in for macOS refusing changes to a launcher that just started.
          let folder = app.deletingLastPathComponent().path
          try #require(chmod(folder, 0o555) == 0)
          defer { chmod(folder, 0o755) }
          #expect(throws: (any Error).self) {
            try AppLauncher.repair(app, in: root, executable: program)
          }
          var retried = false
          let repaired = try AppLauncher.repair(
            app, in: root, executable: program, patience: .seconds(30)
          ) {
            guard !retried else { return }
            retried = true
            #expect(chmod(folder, 0o755) == 0)
          }
          #expect(retried)
          #expect(repaired?.changed == true)
          try #expect(code(of: app) == genuine)
        }
      }

      @Test func anythingButASignedArm64ProgramIsRefused() throws {
        // This one is universal, a script is no program, and a cut file is damaged.
        let program = try Data(contentsOf: TestProgram.genuine.get())
        #expect(LauncherProgram(program) != nil)
        #expect(LauncherProgram(try Data(contentsOf: URL(filePath: "/usr/bin/true"))) == nil)
        #expect(LauncherProgram(Data("#!/bin/sh\n".utf8)) == nil)
        for count in [0, 3, 31, 40, 200, program.count - 1] {
          #expect(LauncherProgram(program.prefix(count)) == nil)
        }
      }

      private func apply(_ change: Change, to app: URL) throws {
        let files = FileManager.default
        let binary = app.appending(path: "Contents/MacOS/PlayerLauncher")
        let resources = app.appending(path: "Contents/Resources")
        switch change {
        case .executable:
          try files.removeItem(at: binary)
          try files.copyItem(at: TestProgram.impostor.get(), to: binary)
          try resign(app)
        case .icon:
          try Data("other".utf8).write(to: resources.appending(path: "AppIcon.icns"))
          try resign(app)
        case .environment:
          var info = try propertyList(app)
          info["LSEnvironment"] = ["DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib"]
          try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
          try resign(app)
        case .library:
          try files.copyItem(
            at: TestProgram.impostor.get(), to: resources.appending(path: "a.dylib"))
          try resign(app)
        case .entitlement:
          let entitlements = app.deletingLastPathComponent().appending(path: "e.plist")
          try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.get-task-allow": true], format: .xml, options: 0
          ).write(to: entitlements)
          try resign(app, options: ["--options", "runtime", "--entitlements", entitlements.path])
        case .softRuntime:
          try resign(app, options: [])
        case .notice:
          try Data("none".utf8).write(to: resources.appending(path: "LICENSE"))
          try resign(app)
        case .finderFile:
          // Outside `Contents`, so swapping `Contents` alone cannot fix it.
          try Data().write(to: app.appending(path: ".DS_Store"))
        }
      }

      @Test func aLauncherKnowsTheManagerThatMadeIt() throws {
        try withFolder { root in
          let app = try make(in: root).url
          let sealed = try #require(
            propertyList(app)[AppLauncher.managerKey] as? String)
          // Ad hoc, so only this very build will do.
          #expect(sealed.hasPrefix("cdhash "))
          for (program, isManager) in [
            (TestProgram.genuine, true), (TestProgram.impostor, false),
          ] {
            let process = Process()
            process.executableURL = try program.get()
            try process.run()
            defer {
              process.terminate()
              process.waitUntilExit()
            }
            #expect(
              AppLauncher.isRunning(process.processIdentifier, requirement: sealed) == isManager)
          }
        }
      }

      private func accepts(_ process: pid_t, _ app: URL, _ root: URL) throws -> Bool {
        AppLauncher.owner(
          ofProcess: process, launcher: app, in: root, executable: try TestProgram.genuine.get())
          == owner
      }

      /// Starts the stand-in program directly, without Launch Services.
      private func withProcess(_ app: URL, _ test: (pid_t) throws -> Void) throws {
        let process = Process()
        process.executableURL = app.appending(path: "Contents/MacOS/PlayerLauncher")
        try process.run()
        defer {
          process.terminate()
          process.waitUntilExit()
        }
        try test(process.processIdentifier)
      }
    }
  }
#endif
