#if os(macOS)
  import APKInspector
  import Foundation
  import Testing

  @testable import PlayerCore

  @Suite("Guest installation", .timeLimit(.minutes(1)))
  struct InstallProtocolTests {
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
            signal.yield()
            try guest.waitForClose()
          },
          test: { client in
            let install = Task {
              defer { signal.finish() }
              try await client.install(archive)
            }
            defer { install.cancel() }
            var requests = received.makeAsyncIterator()
            _ = await requests.next()
            let other = try PackageArchive(url: second)
            #expect(other.summary.packageName != archive.summary.packageName)
            install.cancel()
            await expectError(CancellationError()) { try await install.value }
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
  }
#endif
