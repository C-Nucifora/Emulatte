#if os(macOS)
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  private let grant = UUID()
  private let revision = UUID()

  @Suite("Guest accessibility", .timeLimit(.minutes(1)))
  struct GuestAccessibilityTests {
    @Test func statusDoesNotOpenAService() async throws {
      let instance = UUID()
      try await withGuest(
        script: { peer in
          try peer.expectRequest(["v": 1, "op": "a11y.status"])
          try peer.reply(
            """
            {"v":1,"ok":true,"instance":"\(instance)","revision":"\(revision)","revoked":true}
            """)
          try peer.waitForClose()
        },
        test: { client in
          let status = try await client.accessibilityStatus()
          #expect(status.instance == instance && status.revision == revision && status.revoked == true)
          #expect(status.enabled == nil)
        })
    }

    @Test func oldGuestCannotFallBackToAnUnconditionalSession() async throws {
      try await withGuest(
        script: { peer in
          try peer.expectRequest(["v": 1, "op": "a11y.status"])
          try peer.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          await expectError(GuestAccessibilityError.unsupported) {
            _ = try await client.accessibilityStatus()
          }
        })
    }

    @Test func reportsAndroidSwitchOffAfterReady() async throws {
      try await withGuest(
        script: { peer in
          try peer.expectRequest([
            "v": 1, "op": "a11y.connect", "revision": revision.uuidString,
            "grant": grant.uuidString,
          ])
          try peer.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try peer.reply(#"{"v":1,"ok":true,"event":"revoked"}"#)
        },
        test: { client in
          await expectError(GuestAccessibilityError.revoked) {
            try await client.accessibilitySession(revision: revision, grant: grant) {}
          }
        })
    }

    @Test func endsTheSessionWhenAndroidDisconnectsTheService() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "a11y.connect", "revision": revision.uuidString,
            "grant": grant.uuidString,
          ])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"disconnected"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let (events, ready) = AsyncStream.makeStream(of: Bool.self)
          try await client.accessibilitySession(revision: revision, grant: grant) {
            ready.yield(true)
          }
          ready.finish()
          var iterator = events.makeAsyncIterator()
          let first = await iterator.next()
          let end = await iterator.next()
          #expect(first == true)
          #expect(end == nil)
        })
    }

    @Test func cancellationReleasesTheService() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "a11y.connect", "revision": revision.uuidString,
            "grant": grant.uuidString,
          ])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let (events, ready) = AsyncStream.makeStream(of: Bool.self)
          let session = Task {
            defer { ready.finish() }
            try await client.accessibilitySession(revision: revision, grant: grant) {
              ready.yield(true)
            }
          }
          defer { session.cancel() }
          let result = try await bounded {
            try #require(await events.first { _ in true } == true)
            session.cancel()
            return await session.result
          }
          #expect(throws: CancellationError.self) { try result.get() }
        })
    }

    @Test func eachWatchDeliversASnapshotBeforeReadingAnother() async throws {
      let steps = Mutex<[String]>([])
      let next = Mutex(0)
      try await GuestClient.readAccessibilityEvents(
        read: {
          let index = next.withLock { count in
            defer { count += 1 }
            return count
          }
          steps.withLock { $0.append("read \(index)") }
          if index == 0 { return .ready }
          if index == 3 { return .disconnected }
          guard index < 3 else { return nil }
          let json = #"{"seq":\#(index),"roots":[],"nodes":[],"truncated":false}"#
          return .snapshot(try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8)))
        },
        receive: { event in
          switch event {
          case .ready: steps.withLock { $0.append("ready") }
          case .snapshot(let snapshot): steps.withLock { $0.append("apply \(snapshot.seq)") }
          case .disconnected: steps.withLock { $0.append("closed") }
          default: Issue.record("Unexpected watch event.")
          }
        })
      let order = steps.withLock { $0 }
      #expect(order == ["read 0", "ready", "read 1", "apply 1", "read 2", "apply 2", "read 3", "closed"])
    }

    @Test func readsSnapshotsAnnouncementsAndLockEvents() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "a11y.watch", "grant": grant.uuidString, "display": 37,
          ])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.reply(
            """
            {"v":1,"ok":true,"event":"snapshot","seq":7,"roots":[1],"focus":null,
             "truncated":true,"nodes":[
               {"id":1,"role":"future","bounds":[0,0,700,900],"children":[2],"extra":true},
               {"id":2,"role":"textField","bounds":[4,5,6,7],"children":[],"password":true,
                "value":"••","selection":[0,2],"enabled":false,
                "actions":["click","future",{"id":42,"label":"Edit"}]}]}
            """)
          try guest.reply(#"{"v":1,"ok":true,"event":"announce","priority":"high","text":"Hi"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"locked"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"disconnected"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let (events, sink) = AsyncStream.makeStream(of: GuestAccessibilityEvent.self)
          try await client.watchAccessibility(grant: grant, display: 37) { sink.yield($0) }
          sink.finish()
          var iterator = events.makeAsyncIterator()
          guard case .ready? = await iterator.next(),
            case .snapshot(let tree)? = await iterator.next(),
            case .announce("Hi", true)? = await iterator.next(),
            case .locked? = await iterator.next(),
            case .disconnected? = await iterator.next(), case nil = await iterator.next()
          else {
            Issue.record("Unexpected watch event order.")
            return
          }
          #expect(tree.seq == 7)
          #expect(tree.truncated)
          #expect(tree.focus == nil)
          #expect(tree.roots == [1])
          try #require(tree.nodes.count == 2)
          let root = tree.nodes[0]
          #expect(root.role == .unknown)
          #expect(root.isEnabled)
          #expect(root.children == [2])
          let field = tree.nodes[1]
          #expect(!field.isEnabled)
          #expect(field.bounds.bottom == 7)
          #expect(field.selection == [0, 2])
          #expect(field.password == true)
          guard
            field.actions == [.named("click"), .named("future"), .custom(id: 42, label: "Edit")]
          else {
            Issue.record("Lost an action while decoding.")
            return
          }
        })
    }

    @Test(arguments: [
      GuestAccessibilityError.busy, .revoked, .unavailable, .unsupported, .rejected,
    ])
    func sanitizesSessionFailures(error: GuestAccessibilityError) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "a11y.connect", "revision": revision.uuidString,
            "grant": grant.uuidString,
          ])
          switch error {
          case .unsupported: try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
          case .rejected: try guest.reply(#"{"v":1,"ok":false,"error":"private detail"}"#)
          default: try guest.reply(#"{"v":1,"ok":false,"code":"\#(error.rawValue)"}"#)
          }
        },
        test: { client in
          await expectError(error) {
            try await client.accessibilitySession(revision: revision, grant: grant) {}
          }
        })
    }

    @Test(arguments: [GuestAccessibilityError.disabled, .stale, .refused, .locked])
    func decodesActionFailures(error: GuestAccessibilityError) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "a11y.action", "grant": grant.uuidString, "display": 9, "node": 10,
            "action": ["id": 832],
          ])
          try guest.reply(#"{"v":1,"ok":false,"code":"\#(error.rawValue)"}"#)
        },
        test: { client in
          await expectError(error) {
            try await client.accessibilityAction(
              grant: grant, display: 9, node: 10, action: .custom(id: 832, label: "Edit"))
          }
        })
    }

    @Test(arguments: ["setText", "setSelection", "click"])
    func sendsOnlyTheRequestedArguments(action: String) async throws {
      try await withGuest(
        script: { guest in
          var expected: [String: Any] = [
            "v": 1, "op": "a11y.action", "grant": grant.uuidString, "display": 5, "node": 2,
            "action": action,
          ]
          if action == "setText" { expected["text"] = "📖" }
          if action == "setSelection" { expected["selection"] = [0, 2] }
          let size = try guest.read(4).reduce(0) { ($0 << 8) | Int($1) }
          let request = try JSONSerialization.jsonObject(with: guest.read(size)) as? NSDictionary
          guard request == NSDictionary(dictionary: expected) else {
            throw GuestPeerError("Incorrect accessibility action fields.")
          }
          try guest.reply(#"{"v":1,"ok":true}"#)
        },
        test: { client in
          try await client.accessibilityAction(
            grant: grant, display: 5, node: 2, action: .named(action),
            text: action == "setText" ? "📖" : nil,
            selection: action == "setSelection" ? [0, 2] : nil)
        })
    }

    @Test func ignoresContentBeforeWatchReady() async throws {
      try await withGuest(
        script: { peer in
          try peer.expectRequest([
            "v": 1, "op": "a11y.watch", "grant": grant.uuidString, "display": 7,
          ])
          try peer.reply(#"{"v":1,"ok":true,"event":"announce","text":"early"}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            try await client.watchAccessibility(grant: grant, display: 7) { _ in
              Issue.record("Published content before the watch was ready.")
            }
          }
        })
    }

    @Test func rejectsMalformedSnapshots() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest([
            "v": 1, "op": "a11y.watch", "grant": grant.uuidString, "display": 0,
          ])
          try guest.reply(#"{"v":1,"ok":true,"event":"ready"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"snapshot","nodes":[]}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            try await client.watchAccessibility(grant: grant, display: 0) { event in
              if case .ready = event { return }
              Issue.record("Unexpected event.")
            }
          }
        })
    }
  }
#endif
