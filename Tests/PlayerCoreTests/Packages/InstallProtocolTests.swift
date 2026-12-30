#if os(macOS)
  import APKInspector
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Guest installation", .timeLimit(.minutes(1)))
  struct InstallProtocolTests {
    @Test func refusesAnOldTargetBeforeOpeningTheGuestConnection() async throws {
      let base = try makeAPK(children: [Node("uses-sdk", [("targetSdkVersion", .int(23))])])
      try await withTemporaryFolder { folder in
        let url = folder.appending(path: "old.apk")
        try base.write(to: url)
        let archive = try PackageArchive(url: url, guestSDK: 33)
        #expect(archive.summary.isInstallable)
        let client = GuestClient(runtime: folder)
        let issue = CompatibilityIssue.targetTooOld(target: 23, minimum: 24)
        await expectError(PlayerError(issue.message)) {
          try await client.install(archive, guestSDK: 37)
        }
      }
    }

    @Test(arguments: [false, true])
    func incompatiblePackagesHaveNoReceipt(split: Bool) async throws {
      let base = try makeAPK()
      let part = try makeAPK(split: "config.fr")
      let bundle = try zip([ZipFile("base.apk", base), ZipFile("fr.apk", part)])
      try await withTemporaryFolder { folder in
        let url = folder.appending(path: split ? "player.apks" : "player.apk")
        try (split ? bundle : base).write(to: url)
        let archive = try PackageArchive(url: url)
        try await withGuest(
          script: { guest in
            _ = try guest.request()
            _ = try guest.read(base.count + (split ? part.count : 0))
            try guest.reply(#"{"v":1,"ok":true,"event":"installPrompt"}"#)
            try guest.reply(#"{"v":1,"ok":false,"error":"install incompatible: private detail"}"#)
          },
          test: { client in
            let prompt = GuestClient.InstallPrompt(supported: true) {}
            do {
              try await client.install(archive, prompt: prompt)
              Issue.record("Android refused this package.")
            } catch GuestError.rejected(let reason) {
              let result = InstallResult.rejection(reason)
              #expect(result.message == InstallResult.incompatible.message)
              #expect(!result.complete)
            }
          })
      }
    }

    @Test(arguments: ["success", "locked", "aborted"])
    func promptIsNotAReceipt(_ outcome: String) async throws {
      let base = try makeAPK()
      let calls = Mutex(0)
      try await withTemporaryFolder { folder in
        let url = folder.appending(path: "example.apk")
        try base.write(to: url)
        let archive = try PackageArchive(url: url)
        try await withGuest(
          script: { guest in
            let parts: [[String: Any]] = [["name": "base.apk", "size": base.count]]
            try guest.expectRequest([
              "v": 1, "op": "install", "package": playerPackage, "parts": parts,
              "installPrompt": true,
            ])
            _ = try guest.read(base.count)
            if outcome != "locked" {
              try guest.reply(#"{"v":1,"ok":true,"event":"installPrompt"}"#)
              try guest.reply(#"{"v":1,"ok":true,"event":"installPrompt"}"#)
            }
            if outcome == "success" {
              try guest.reply(#"{"v":1,"ok":true}"#)
            } else {
              try guest.reply(#"{"v":1,"ok":false,"code":"\#(outcome)"}"#)
            }
          },
          test: { client in
            let prompt = GuestClient.InstallPrompt(supported: true) { calls.withLock { $0 += 1 } }
            if outcome == "success" {
              try await client.install(archive, prompt: prompt)
            } else {
              await expectError(outcome == "locked" ? GuestError.locked : GuestError.installAborted) {
                try await client.install(archive, prompt: prompt)
              }
            }
            #expect(calls.withLock { $0 } == (outcome == "locked" ? 0 : 1))
          })
      }
    }

    @Test(arguments: ["installPrompt", "progress"], [false, true])
    func rejectsUnrequestedInstallEvents(event: String, useFallback: Bool) async throws {
      let base = try makeAPK()
      try await withTemporaryFolder { folder in
        let url = folder.appending(path: "example.apk")
        try base.write(to: url)
        let archive = try PackageArchive(url: url)
        try await withGuest(
          script: { guest in
            let parts: [[String: Any]] = [["name": "base.apk", "size": base.count]]
            try guest.expectRequest([
              "v": 1, "op": "install", "package": playerPackage, "parts": parts,
            ])
            _ = try guest.read(base.count)
            try guest.reply(#"{"v":1,"ok":true,"event":"\#(event)"}"#)
          },
          test: { client in
            let prompt = useFallback ? GuestClient.InstallPrompt(supported: false) {} : nil
            await expectError(GuestError.invalidReply) {
              try await client.install(archive, prompt: prompt)
            }
          })
      }
    }

    @Test(arguments: [
      #"{"v":1,"ok":true,"event":"progress"}"#,
      #"{"v":1,"ok":true,"event":1}"#,
      #"{"v":1,"event":"installPrompt"}"#,
      #"{"ok":true,"event":"installPrompt"}"#,
      #"{"v":1,"ok":true,"event":"#,
    ])
    func rejectsAnInvalidInstallEvent(reply: String) async throws {
      let base = try makeAPK()
      try await withTemporaryFolder { folder in
        let url = folder.appending(path: "example.apk")
        try base.write(to: url)
        let archive = try PackageArchive(url: url)
        try await withGuest(
          script: { guest in
            _ = try guest.request()
            _ = try guest.read(base.count)
            try guest.reply(reply)
          },
          test: { client in
            let prompt = GuestClient.InstallPrompt(supported: true) {
              Issue.record("An invalid event opened the install prompt.")
            }
            await expectError(GuestError.invalidReply) {
              try await client.install(archive, prompt: prompt)
            }
          })
      }
    }

    @Test func canCancelAPendingInstallAfterInspectingAnotherPackage() async throws {
      let base = try makeAPK()
      let (received, signal) = AsyncStream.makeStream(of: Void.self)
      try await withTemporaryFolder { folder in
        let first = folder.appending(path: "first.apk")
        let second = folder.appending(path: "second.apk")
        try base.write(to: first)
        try makeAPK("com.example.other").write(to: second)
        let archive = try PackageArchive(url: first)
        try await withGuest(
          script: { guest in
            defer { signal.finish() }
            let parts: [[String: Any]] = [["name": "base.apk", "size": base.count]]
            try guest.expectRequest([
              "v": 1, "op": "install", "package": playerPackage, "parts": parts,
            ])
            _ = try guest.read(base.count)
            try guest.waitForClose()
          },
          test: { client in
            let install = Task {
              defer { signal.finish() }
              let prompt = GuestClient.InstallPrompt(supported: false) { signal.yield() }
              try await client.install(archive, prompt: prompt)
            }
            defer { install.cancel() }
            try await bounded { try #require(await received.first { _ in true } != nil) }
            let other = try PackageArchive(url: second)
            #expect(other.summary.packageName != archive.summary.packageName)
            install.cancel()
            let result = try await bounded { await install.result }
            #expect(throws: CancellationError.self) { try result.get() }
          })
      }
    }

    @Test func sendsOnlyTheSelectedAPKsInInstallOrder() async throws {
      let base = try makeAPK()
      let arm64 = try makeAPK(split: "config.arm64_v8a", abis: ["arm64-v8a"])
      let bundle = try zip([
        ZipFile("splits/base-x86.apk", try makeAPK(split: "config.x86", abis: ["x86"])),
        ZipFile("splits/base-arm64_v8a.apk", arm64, deflated: true),
        ZipFile("splits/base-master.apk", base),
      ])
      try await withTemporaryFolder { folder in
        let url = folder.appending(path: "player.apks")
        try bundle.write(to: url)
        let archive = try PackageArchive(url: url)
        try await withGuest(
          script: { guest in
            let parts: [[String: Any]] = [
              ["name": "base.apk", "size": base.count],
              ["name": "split_config.arm64_v8a.apk", "size": arm64.count],
            ]
            try guest.expectRequest([
              "v": 1, "op": "install", "package": playerPackage, "parts": parts,
            ])
            guard try guest.read(base.count) == base else {
              throw GuestPeerError("The first part differs from the base APK.")
            }
            guard try guest.read(arm64.count) == arm64 else {
              throw GuestPeerError("The second part differs from the arm64 split.")
            }
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
          test: { client in try await client.install(archive) })
      }
    }

    @Test func aRetrySkipsOnlyMatchingFilesThatItCopied() async throws {
      let manifest = """
        {"expansions":[
          {"file":"old","install_path":"Android/obb/\(playerPackage)/old.obb"},
          {"file":"payload","install_path":"Android/obb/\(playerPackage)/main.obb","size":1},
          {"file":"Android/obb/\(playerPackage)/empty.obb"}
        ]}
        """
      let data = Data(repeating: 42, count: 8192)
      let counts = Mutex<[UInt64]>([])
      try await withGame(
        files: [
          ZipFile("manifest.json", Data(manifest.utf8)), ZipFile("old", Data(count: 5)),
          ZipFile("payload", data, deflated: true),
          ZipFile("Android/obb/\(playerPackage)/empty.obb", Data()),
        ],
        beforeInstall: sameVersion,
        listing: """
          {"v":1,"ok":true,"files":[{"name":"old.obb","size":5,"allocated":0},{"name":"main.obb","size":1}]}
          """,
        imports: [
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage,
              "name": "main.obb", "size": data.count,
            ])
            guard try guest.read(data.count) == data else {
              throw GuestPeerError("The game data changed.")
            }
            try guest.reply(#"{"v":1,"ok":true}"#)
          },
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage,
              "name": "empty.obb", "size": 0,
            ])
            try guest.reply(#"{"v":1,"ok":true}"#)
            try guest.waitForClose()
          },
        ]
      ) { client, archive in
        #expect(archive.summary.obbBytes == 8197)
        try await client.install(archive, resuming: earlier(copied: ["old.obb", "main.obb"])) {
          bytes in counts.withLock { $0.append(bytes) }
        }
        #expect(counts.withLock { $0 } == [0, 5, 8197])
      }
    }

    @Test(arguments: [true, false])
    func anUpdateStopsTheRetryAndForgetsOldGameData(beforeListing: Bool) async throws {
      // A changed version takes precedence over the space check and any earlier receipt.
      let version = beforeListing ? 8 : 7
      let listing = """
        {"v":1,"ok":true,"versionCode":\(version),"updated":1800000000123,"free":\(beforeListing ? 0 : 1),
         "files":[{"name":"main.obb","size":1}]}
        """
      try await withGame(
        files: [
          ZipFile("Android/obb/\(playerPackage)/main.obb", Data([1])),
          ZipFile("Android/obb/\(playerPackage)/patch.obb", Data([2])),
        ],
        beforeInstall: sameVersion,
        listing: listing,
        imports: beforeListing ? [] : [
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage, "versionCode": 7,
              "updated": 1_800_000_000_123, "name": "patch.obb", "size": 1,
            ])
            _ = try guest.read(1)
            try guest.reply(#"{"v":1,"ok":false,"code":"app_changed","error":"App changed."}"#)
          }
        ]
      ) { client, archive in
        do {
          try await client.install(archive, resuming: earlier(copied: ["main.obb"]))
          Issue.record("The app changed while the copy was pending.")
        } catch let failure as GameDataFailure {
          #expect(failure.reason == .appChanged)
          #expect(failure.confirmed == 0)
          #expect(failure.copied.isEmpty)
          var items = [
            PackageItem(url: archive.url, inspection: .success(archive), sdk: PackageArchive.guestSDK)
          ]
          items.recordInstall(.incomplete(failure), for: items[0].id)
          let lookups = items.reconcileReceipts(with: [])
          #expect(lookups.isEmpty)
          #expect(items[0].lastCopy == nil)
          #expect(items[0].result.needsCheck)
          let stopped = items[0].result.disconnected(installing: false, copyingGameData: false)
          #expect(items[0].result.message?.contains("version") == true)
          #expect(stopped.message == items[0].result.message)
        }
      }
    }

    @Test(arguments: [
      #"{"v":1,"ok":true,"versionCode":6,"files":[{"name":"main.obb","size":4}]}"#,
      #"{"v":1,"ok":true,"versionCode":7,"updated":42,"files":[{"name":"main.obb","size":4}]}"#,
      #"{"v":1,"ok":true,"versionCode":7,"files":[{"name":"main.obb","size":4}]}"#,
      #"{"v":1,"ok":true,"files":[{"name":"main.obb","size":4}]}"#,
      #"{"v":1,"ok":false,"error":"Package not installed."}"#,
    ])
    func rechecksTheVersionBeforeReinstallingTheAPK(_ before: String) async throws {
      // After reinstalling, the APK matches even if another install replaced main.obb.
      let files = [("main.obb", Data("good".utf8)), ("patch.obb", Data("next".utf8))]
      try await withGame(
        files: files.map { ZipFile("Android/obb/\(playerPackage)/\($0.0)", $0.1) },
        beforeInstall: before,
        listing: #"{"v":1,"ok":true,"versionCode":7,"files":[{"name":"main.obb","size":4}]}"#,
        imports: files.map { name, data in
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage, "versionCode": 7,
              "name": name, "size": data.count,
            ])
            guard try guest.read(data.count) == data else {
              throw GuestPeerError("The retry sent the wrong game data.")
            }
            try guest.reply(#"{"v":1,"ok":true}"#)
          }
        }
      ) { client, archive in
        let failure = GameDataFailure(
          reason: .failed, confirmed: 1, total: 2, file: "patch.obb", copied: ["main.obb"],
          updated: 41)
        try await client.install(archive, resuming: failure)
      }
    }

    /// The files in Android can come from another archive, so a matching size proves nothing.
    @Test func aNewInstallReplacesGameDataOfTheSameSize() async throws {
      try await withGame(
        files: [ZipFile("Android/obb/\(playerPackage)/main.obb", Data("good".utf8))],
        listing: #"{"v":1,"ok":true,"files":[{"name":"main.obb","size":4}]}"#,
        imports: [
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage, "name": "main.obb", "size": 4,
            ])
            guard try guest.read(4) == Data("good".utf8) else {
              throw GuestPeerError("The game data changed.")
            }
            try guest.reply(#"{"v":1,"ok":true}"#)
          }
        ]
      ) { client, archive in try await client.install(archive) }
    }

    @Test func olderGuestKeepsTheInstalledApp() async throws {
      try await withGame(
        files: [ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 1))],
        listing: #"{"v":1,"ok":false,"error":"unknown operation"}"#, imports: []
      ) { client, archive in
        do {
          try await client.install(archive)
          Issue.record("Expected a warning about missing game data.")
        } catch let failure as GameDataFailure {
          #expect(failure.reason == .unsupported)
          #expect(failure.localizedDescription.contains("No game data was copied."))
        }
      }
    }

    @Test func detectsMissingPermissionWhenListingGameData() async throws {
      try await withGame(
        files: [ZipFile("Android/obb/\(playerPackage)/main.obb", Data())],
        beforeInstall: sameVersion,
        listing: permissionReply, imports: []
      ) { client, archive in
        do {
          try await client.install(archive, resuming: earlier(copied: ["main.obb"]))
          Issue.record("Expected a setup failure.")
        } catch let failure as GameDataFailure {
          #expect(failure.reason == .needsPermission)
          #expect(failure.file == nil)
          #expect(failure.copied == ["main.obb"])
        }
      }
    }

    @Test func refusesGameDataThatCannotFitBeforeCopyingAnyOfIt() async throws {
      try await withGame(
        files: [
          ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 3)),
          ZipFile("Android/obb/\(playerPackage)/patch.obb", Data(count: 2)),
        ],
        // Either file fits on its own.
        listing: #"{"v":1,"ok":true,"files":[],"free":4}"#, imports: []
      ) { client, archive in
        do {
          try await client.install(archive)
          Issue.record("Expected the game data not to fit.")
        } catch let failure as GameDataFailure {
          #expect(failure.confirmed == 0)
          #expect(failure.file == nil)
          #expect(failure.localizedDescription.contains("No game data was copied."))
          #expect(failure.localizedDescription.contains("free"))
        }
      }
    }

    @Test(arguments: [0, 512])
    func sparseGameDataCannotMakeTheNextFileFit(allocated: Int) async throws {
      try await withGame(
        files: [
          ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 4)),
          ZipFile("Android/obb/\(playerPackage)/patch.obb", Data(count: 513)),
        ],
        listing: """
          {"v":1,"ok":true,"files":[{"name":"main.obb","size":524288,"allocated":\(allocated)}],"free":4}
          """, imports: []
      ) { client, archive in
        do {
          try await client.install(archive)
          Issue.record("Expected the game data not to fit.")
        } catch let failure as GameDataFailure {
          #expect(failure.reason == .insufficientSpace(free: 4, needed: 517))
          #expect(failure.confirmed == 0)
          #expect(failure.file == nil)
        }
      }
    }

    @Test(arguments: ["", #","allocated":5"#])
    func countsTheSpaceThatReplacedGameDataGivesBack(allocation: String) async throws {
      func receive(_ name: String, _ size: Int) -> @Sendable (GuestConnection) throws -> Void {
        { guest in
          try guest.expectRequest([
            "v": 1, "op": "obb.import", "package": playerPackage, "name": name, "size": size,
          ])
          _ = try guest.read(size)
          try guest.reply(#"{"v":1,"ok":true}"#)
        }
      }
      try await withGame(
        files: [
          ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 4)),
          ZipFile("Android/obb/\(playerPackage)/patch.obb", Data(count: 5)),
        ],
        listing: #"{"v":1,"ok":true,"files":[{"name":"main.obb","size":5\#(allocation)}],"free":4}"#,
        imports: [receive("main.obb", 4), receive("patch.obb", 5)]
      ) { client, archive in try await client.install(archive) }
    }

    @Test(arguments: [
      ("refused", GameDataFailure.Reason.needsPermission, "Install unknown apps"),
      ("unavailable", .needsRestart, "Restart Android"),
    ])
    func saysHowToGetGameDataAccess(
      code: String, reason: GameDataFailure.Reason, advice: String
    ) async throws {
      let reply = #"{"v":1,"ok":false,"code":"\#(code)","error":"No access."}"#
      try await withGame(
        files: [ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 1))],
        listing: reply, imports: []
      ) { client, archive in
        do {
          try await client.install(archive)
          Issue.record("Expected a setup failure.")
        } catch let failure as GameDataFailure {
          #expect(failure.reason == reason)
          #expect(failure.localizedDescription.contains(advice))
        }
      }
      await expectError(
        reason == .needsRestart ? GuestError.gameDataNeedsRestart : .gameDataRefused
      ) {
        try await withGuest(
          script: { guest in
            _ = try guest.request()
            try guest.reply(reply)
            try guest.waitForClose()
          },
          test: { client in
            try await client.importObb(package: playerPackage, name: "main.obb", size: 0) { _ in }
          })
      }
    }

    @Test func countsBothExistingAndCopiedFilesOnFailure() async throws {
      try await withGame(
        files: [
          ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: 1)),
          ZipFile("Android/obb/\(playerPackage)/patch.obb", Data()),
          ZipFile("Android/obb/\(playerPackage)/old.obb", Data(count: 5)),
        ],
        beforeInstall: #"{"v":1,"ok":true,"versionCode":7,"updated":41,"files":[{"name":"old.obb","size":5}]}"#,
        listing: #"{"v":1,"ok":true,"versionCode":7,"updated":42,"files":[{"name":"old.obb","size":5}]}"#,
        imports: [
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage, "name": "main.obb", "size": 1,
              "versionCode": 7, "updated": 42,
            ])
            _ = try guest.read(1)
            try guest.reply(#"{"v":1,"ok":true}"#)
          },
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage, "name": "patch.obb", "size": 0,
              "versionCode": 7, "updated": 42,
            ])
            try guest.reply(permissionReply)
          },
        ]
      ) { client, archive in
        do {
          var receipt = earlier(copied: ["old.obb"])
          receipt.updated = 41
          try await client.install(archive, resuming: receipt)
          Issue.record("Expected a setup failure.")
        } catch let failure as GameDataFailure {
          #expect(failure.reason == .needsPermission)
          #expect(failure.confirmed == 2)
          #expect(failure.copied == ["main.obb", "old.obb"])
          #expect(failure.updated == 42)
          #expect(failure.total == 3)
          #expect(failure.file == "patch.obb")
        }
      }
    }

    @Test func cancellingGameDataClosesTheUploadBeforeTheLastByte() async throws {
      let chunk = 1 << 20
      try await withGame(
        files: [ZipFile("Android/obb/\(playerPackage)/main.obb", Data(count: chunk + 1))],
        listing: #"{"v":1,"ok":true,"files":[]}"#,
        imports: [
          { guest in
            try guest.expectRequest([
              "v": 1, "op": "obb.import", "package": playerPackage,
              "name": "main.obb", "size": chunk + 1,
            ])
            _ = try guest.read(chunk)
            try guest.waitForClose()
          }
        ]
      ) { client, archive in
        // Cancel on the progress callback itself, before it can send the final byte.
        let upload = Mutex<Task<Void, any Error>?>(nil)
        let install = upload.withLock { pending in
          let task = Task {
            try await client.install(archive) { bytes in
              if bytes == chunk { upload.withLock { $0.take() }?.cancel() }
            }
          }
          pending = task
          return task
        }
        defer { upload.withLock { $0.take() }?.cancel() }
        do {
          try await bounded { try await install.value }
          Issue.record("Expected a cancelled game data transfer.")
        } catch let failure as GameDataFailure {
          #expect(upload.withLock { $0 == nil })
          #expect(failure.reason == .cancelled)
          #expect(failure.confirmed == 0)
          #expect(failure.file == "main.obb")
        }
      }
    }
  }

  private func earlier(copied: Set<String>) -> GameDataFailure {
    GameDataFailure(
      reason: .cancelled, confirmed: copied.count, total: 3, file: nil, copied: copied)
  }

  private let sameVersion = """
    {"v":1,"ok":true,"versionCode":7,"files":[{"name":"old.obb","size":5},{"name":"main.obb","size":1}]}
    """

  private let permissionReply = """
    {"v":1,"ok":false,"error":"Allow Emulatte Guest Service to install unknown apps \
    in Android Settings, then restart Android for expansion file access."}
    """

  private func withGame(
    files: [ZipFile], beforeInstall: String? = nil, listing: String,
    imports: [@Sendable (GuestConnection) throws -> Void],
    test: (GuestClient, PackageArchive) async throws -> Void
  ) async throws {
    let base = try makeAPK()
    let bundle = try zip([ZipFile("base.apk", base)] + files)
    try await withTemporaryFolder { folder in
      let url = folder.appending(path: "game.xapk")
      try bundle.write(to: url)
      let archive = try PackageArchive(url: url)
      let checks = beforeInstall == nil ? 0 : 1
      let index = Mutex(-checks)
      try await withGuest(
        in: folder, connections: checks + 2 + imports.count,
        script: { guest in
          let step = index.withLock { value in
            defer { value += 1 }
            return value
          }
          switch step {
          case -1:
            try guest.expectRequest(["v": 1, "op": "obb.list", "package": playerPackage])
            guard let beforeInstall else { throw GuestPeerError("Unexpected pre-install check.") }
            try guest.reply(beforeInstall)
          case 0:
            let parts: [[String: Any]] = [["name": "base.apk", "size": base.count]]
            try guest.expectRequest([
              "v": 1, "op": "install", "package": playerPackage, "parts": parts,
            ])
            guard try guest.read(base.count) == base else {
              throw GuestPeerError("The game APK changed.")
            }
            try guest.reply(#"{"v":1,"ok":true}"#)
          case 1:
            try guest.expectRequest(["v": 1, "op": "obb.list", "package": playerPackage])
            if imports.isEmpty {
              // An unexpected upload should fail to connect, not wait for an absent reader.
              try FileManager.default.removeItem(at: folder.appending(path: "vsock.sock"))
            }
            try guest.reply(listing)
          default:
            try imports[step - 2](guest)
          }
        },
        test: { client in try await test(client, archive) })
    }
  }
#endif
