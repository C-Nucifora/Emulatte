#if os(macOS)
  import CoreGraphics
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  @Suite("Text input session", .timeLimit(.minutes(1)))
  struct TextInputProtocolTests {
    private static let ready = #"{"v":1,"ok":true,"event":"ready"}"#

    @Test func attachesToThePortAndSendsEachOperationAsOneFrame() async throws {
      let (frames, read) = AsyncStream<Void>.makeStream()
      try await withGuest(
        script: { guest in
          defer { read.finish() }
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 3])
          try guest.reply(Self.ready)
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 1, "text": "café 你好 😀"])
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 2, "text": "é", "replace": 1])
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 3, "text": ""])
          try guest.expectRequest(["v": 1, "op": "compose", "seq": 4, "text": "ni"])
          try guest.expectRequest([
            "v": 1, "op": "compose", "seq": 5, "text": "にほんご", "selection": [0, 2],
          ])
          try guest.expectRequest([
            "v": 1, "op": "compose", "seq": 6, "text": "하", "selection": [0, 0], "replace": 1,
          ])
          try guest.expectRequest(["v": 1, "op": "finish", "seq": 7, "suffix": true])
          try guest.expectRequest(["v": 1, "op": "delete", "seq": 8, "before": 4])
          try guest.expectRequest(["v": 1, "op": "action", "seq": 9, "id": 3])
          try guest.expectRequest(["v": 1, "op": "key", "seq": 10, "code": 66])
          try guest.expectRequest(["v": 1, "op": "key", "seq": 11, "code": 21, "meta": 4097])
          read.yield()
          try guest.waitForClose()
        },
        test: { client in
          let connection = try await TextInputConnection.open(client, port: 3)
          let operations: [TextInputOperation] = [
            .commit(text: "café 你好 😀", replacing: 0),
            .commit(text: "é", replacing: 1),
            .commit(text: "", replacing: 0),
            // A caret after the text is the guest's default, so it is not sent.
            .compose(text: "ni", selection: 2..<2, replacing: 0),
            .compose(text: "にほんご", selection: 0..<2, replacing: 0),
            .compose(text: "하", selection: 0..<0, replacing: 1),
            .finish(suffix: true),
            .delete(before: 4),
            .action(id: 3),
            .key(code: 66, meta: 0),
            .key(code: 21, meta: 4097),
          ]
          for (index, operation) in operations.enumerated() {
            connection.send(try operation.frame(sequence: UInt64(index + 1)))
          }
          var received = frames.makeAsyncIterator()
          try #require(await received.next() != nil)
          connection.close()
        })
    }

    @Test func surrogatePairsCountAsTwoUnitsInASelection() throws {
      let body = try TextInputOperation.compose(text: "a😀", selection: 3..<3, replacing: 0)
        .frame(sequence: 1)
      let frame = try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
      #expect(frame == ["v": 1, "op": "compose", "seq": 1, "text": "a😀"])
      let inside = try TextInputOperation.compose(text: "a😀", selection: 1..<1, replacing: 0)
        .frame(sequence: 2)
      let other = try #require(try JSONSerialization.jsonObject(with: inside) as? NSDictionary)
      #expect(other["selection"] as? [Int] == [1, 1])
    }

    @Test func anOperationNamesTheKeysSentBeforeIt() throws {
      let body = try TextInputOperation.commit(text: "a", replacing: 0)
        .frame(sequence: 4, keys: [14, -14], skipped: 3)
      let frame = try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
      #expect(
        frame == ["v": 1, "op": "commit", "seq": 4, "text": "a", "keys": [14, -14], "skipped": 3])
      let plain = try TextInputOperation.finish(suffix: false).frame(sequence: 5, keys: [], skipped: 0)
      let other = try #require(try JSONSerialization.jsonObject(with: plain) as? NSDictionary)
      #expect(other == ["v": 1, "op": "finish", "seq": 5, "suffix": false])
      let question = try TextInputOperation.settle.frame(sequence: 6, keys: [15], skipped: 0)
      let last = try #require(try JSONSerialization.jsonObject(with: question) as? NSDictionary)
      #expect(last == ["v": 1, "op": "finish", "seq": 6, "settle": true, "keys": [15]])
    }

    @Test func deliversWhatTheGuestSaysAboutTheEditor() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 0])
          try guest.reply(Self.ready)
          try guest.reply(#"{"v":1,"ok":true,"event":"idle"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"idle","password":true}"#)
          try guest.reply(
            #"{"v":1,"ok":true,"event":"editor","display":4,"package":"com.example.notes","#
              + #""inputType":131073,"imeOptions":1073741824,"password":false,"restart":false}"#)
          try guest.reply(
            #"{"v":1,"ok":true,"event":"caret","rect":[540,1200,540,1260],"size":[1080,2400]}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"caret"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"applied","seq":7}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"moved","seq":7,"composing":true}"#)
          try guest.reply(
            #"{"v":1,"ok":true,"event":"editor","display":4,"package":"com.example.bank","#
              + #""inputType":129,"imeOptions":6,"password":true,"restart":true,"action":99}"#)
          // A newer guest may say more. This version passes over it.
          try guest.reply(#"{"v":1,"ok":true,"event":"context","before":"never read"}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"applied","seq":18446744073709551615}"#)
          try guest.waitForClose()
        },
        test: { client in
          let connection = try await TextInputConnection.open(client, port: 0)
          var events: [TextInputEvent?] = []
          for _ in 0..<10 { events.append(try await connection.next()) }
          connection.close()
          let notes = TextInputEvent.Editor(
            display: 4, package: "com.example.notes", inputType: 0x20001,
            imeOptions: 0x4000_0000, action: nil, isPassword: false)
          let bank = TextInputEvent.Editor(
            display: 4, package: "com.example.bank", inputType: 0x81, imeOptions: 6, action: 99,
            isPassword: true)
          let caret = TextInputEvent.Caret(
            rect: CGRect(x: 540, y: 1200, width: 0, height: 60),
            displaySize: CGSize(width: 1080, height: 2400))
          #expect(
            events == [
              .idle(password: false), .idle(password: true), .editor(notes, restarted: false),
              .caret(caret), .caret(nil), .applied(7),
              .moved(through: 7, composing: true), .editor(bank, restarted: true), nil,
              .applied(.max),
            ])
        })
    }

    @Test(arguments: [
      "not JSON",
      #"{"v":2,"ok":true,"event":"idle"}"#,
      #"{"v":1,"ok":true}"#,
      #"{"v":1,"ok":true,"event":"editor","display":4,"package":"a","inputType":1,"#
        + #""password":false}"#,
      #"{"v":1,"ok":true,"event":"editor","display":4,"package":"a","inputType":"1","#
        + #""imeOptions":0,"password":false}"#,
      #"{"v":1,"ok":true,"event":"caret","rect":[1,2,3],"size":[4,5]}"#,
      #"{"v":1,"ok":true,"event":"caret","rect":[1,2,3,4]}"#,
      #"{"v":1,"ok":true,"event":"caret","rect":[9,2,3,4],"size":[4,5]}"#,
      #"{"v":1,"ok":true,"event":"caret","rect":[1,2,3,4],"size":[0,5]}"#,
      #"{"v":1,"ok":true,"event":"applied"}"#,
      #"{"v":1,"ok":true,"event":"applied","seq":-1}"#,
      #"{"v":1,"ok":true,"event":"moved","composing":false}"#,
    ])
    func rejectsCorruptEvents(payload: String) async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 1])
          try guest.reply(Self.ready)
          try guest.reply(payload)
        },
        test: { client in
          let connection = try await TextInputConnection.open(client, port: 1)
          await expectError(GuestError.invalidReply) { _ = try await connection.next() }
        })
    }

    @Test func aGuestWithoutTheOperationDeclines() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 2])
          try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#)
        },
        test: { client in
          await expectError(GuestError.rejected("unknown operation")) {
            _ = try await TextInputConnection.open(client, port: 2)
          }
        })
    }

    /// A window asks before Android has its display. The guest answers that like an old one
    /// that can't type. The next request comes when the display is there, or by itself.
    @Test(arguments: [true, false])
    func aRefusedWindowAsksAgain(whenItsDisplayArrives: Bool) async throws {
      let isFirst = Mutex(true)
      try await withTemporaryFolder { runtime in
        try await withGuest(
          in: runtime, connections: 2,
          script: { guest in
            try guest.expectRequest(["v": 1, "op": "text.attach", "port": 2])
            let refuses = isFirst.withLock { isFirst in
              defer { isFirst = false }
              return isFirst
            }
            if refuses { return try guest.reply(#"{"v":1,"ok":false,"error":"unknown operation"}"#) }
            try guest.reply(Self.ready)
            try guest.reply(
              #"{"v":1,"ok":true,"event":"editor","display":9,"package":"notes","#
                + #""inputType":1,"imeOptions":6,"password":false}"#)
            try guest.waitForClose()
          },
          test: { client in
            let probe = await SessionProbe(client: client, port: 2, hasOwnConnection: true)
            // Only one of the two can be what makes it ask.
            await probe.wait(whenItsDisplayArrives ? .seconds(1000) : .zero)
            await probe.start()
            #expect(await probe.next() == .lost)
            if whenItsDisplayArrives { await probe.start() }
            let next = try await bounded { await probe.next() }
            #expect(
              next == .editor(display: 9, package: "notes", inputType: 1, imeOptions: 6, action: nil))
            await probe.session.stop()
          })
      }
    }

    @Test func theSessionOnlyStartsOnceTheGuestIsReady() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 2])
          try guest.reply(#"{"v":1,"ok":true,"event":"idle"}"#)
        },
        test: { client in
          await expectError(GuestError.invalidReply) {
            _ = try await TextInputConnection.open(client, port: 2)
          }
        })
    }

    @Test func cancellingAnIdleSessionClosesTheConnection() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 5])
          try guest.reply(Self.ready)
          try guest.waitForClose()
        },
        test: { client in
          let connection = try await TextInputConnection.open(client, port: 5)
          let (started, signal) = AsyncStream<Void>.makeStream()
          let reading = Task {
            defer { signal.finish() }
            return try await connection.next { signal.yield() }
          }
          defer { connection.close() }
          let result = try await bounded {
            var reads = started.makeAsyncIterator()
            try #require(await reads.next() != nil)
            reading.cancel()
            return await reading.result
          }
          #expect(throws: CancellationError.self) { _ = try result.get() }
        })
    }

    @Test func aSessionTypesNumbersItsOperationsAndTellsItsDelegate() async throws {
      try await withGuest(
        script: { guest in
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 7])
          try guest.reply(Self.ready)
          try guest.reply(
            #"{"v":1,"ok":true,"event":"editor","display":9,"package":"com.example.chat","#
              + #""inputType":1,"imeOptions":4,"password":false,"restart":false}"#)
          try guest.expectRequest(["v": 1, "op": "compose", "seq": 1, "text": "요"])
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 2, "text": "요"])
          try guest.reply(#"{"v":1,"ok":true,"event":"applied","seq":2}"#)
          try guest.reply(
            #"{"v":1,"ok":true,"event":"caret","rect":[10,20,10,50],"size":[100,200]}"#)
          try guest.expectRequest(["v": 1, "op": "action", "seq": 3, "id": 4])
          try guest.reply(#"{"v":1,"ok":true,"event":"moved","seq":3,"composing":false}"#)
          try guest.reply(#"{"v":1,"ok":true,"event":"idle"}"#)
          try guest.waitForClose()
        },
        test: { client in
          let probe = await SessionProbe(client: client, port: 7)
          // Nothing can be sent before the guest is there.
          #expect(await probe.session.commit("early", replacing: 0) == 0)
          await probe.start()
          #expect(
            await probe.next()
              == .editor(
                display: 9, package: "com.example.chat", inputType: 1, imeOptions: 4, action: nil))
          #expect(await probe.session.compose("요", selection: 1..<1, replacing: 0) == 1)
          #expect(await probe.session.commit("요", replacing: 0) == 2)
          #expect(await probe.next() == .applied(2))
          #expect(
            await probe.next()
              == .caret(CGRect(x: 10, y: 20, width: 0, height: 30), CGSize(width: 100, height: 200))
          )
          #expect(await probe.session.performEditorAction(4) == 3)
          #expect(await probe.next() == .displaced(3, composing: false))
          #expect(await probe.next() == .lost)
          await probe.session.stop()
          // Stopping reports the editor as lost once more, and then nothing is sent.
          #expect(await probe.next() == .lost)
          #expect(await probe.session.finishComposing() == 0)
        })
    }

    @Test func stoppingAndStartingAgainKeepsTheNewEditor() async throws {
      try await withTemporaryFolder { runtime in
        let count = Mutex(0)
        try await withGuest(
          in: runtime, connections: 2,
          script: { guest in
            let sequence = count.withLock {
              $0 += 1
              return $0
            }
            try guest.expectRequest(["v": 1, "op": "text.attach", "port": 1])
            try guest.reply(Self.ready)
            try guest.reply(
              #"{"v":1,"ok":true,"event":"editor","display":1,"package":"com.example.notes","#
                + #""inputType":1,"imeOptions":4,"password":false,"restart":false}"#)
            try guest.expectRequest(["v": 1, "op": "commit", "seq": sequence, "text": "a"])
            try guest.reply(#"{"v":1,"ok":true,"event":"applied","seq":\#(sequence)}"#)
            try guest.waitForClose()
          },
          test: { client in
            let probe = await SessionProbe(client: client, port: 1)
            await probe.start()
            for sequence in 1...2 {
              if sequence == 2 {
                await MainActor.run {
                  probe.session.stop()
                  probe.session.start()
                }
                #expect(await probe.next() == .lost)
              }
              #expect(
                await probe.next()
                  == .editor(
                    display: 1, package: "com.example.notes", inputType: 1, imeOptions: 4,
                    action: nil))
              #expect(await probe.session.commit("a", replacing: 0) == UInt64(sequence))
              #expect(await probe.next() == .applied(UInt64(sequence)))
            }
            await probe.session.stop()
          })
      }
    }

    @Test func aGuestThatStopsAnsweringIsDroppedAndNumbersKeepGrowing() async throws {
      let (frames, read) = AsyncStream<Void>.makeStream()
      try await withGuest(
        script: { guest in
          defer { read.finish() }
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 1])
          try guest.reply(Self.ready)
          try guest.reply(#"{"v":1,"ok":true,"event":"idle"}"#)
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 1, "text": "a"])
          read.yield()
          // Never acknowledged.
          try guest.waitForClose()
        },
        test: { client in
          let probe = await SessionProbe(client: client, port: 1)
          await probe.session.setWatchdog(patience: .milliseconds(150)) {
            var received = frames.makeAsyncIterator()
            try #require(await received.next() != nil)
          }
          await probe.start()
          #expect(await probe.next() == .lost)
          try #require(await probe.session.commit("a", replacing: 0) == 1)
          // The session gives the guest up, which the view takes as losing the editor.
          #expect(await probe.next() == .lost)
          #expect(await probe.session.commit("b", replacing: 0) == 0)
          await probe.session.stop()
        })
    }

    @Test func reattachingTheSamePortUsesTheReplacementEditor() async throws {
      let displays = Mutex([9, 17])
      try await withTemporaryFolder { runtime in
        try await withGuest(
          in: runtime, connections: 2,
          script: { guest in
            let display = displays.withLock { $0.removeFirst() }
            try guest.expectRequest(["v": 1, "op": "text.attach", "port": 3])
            try guest.reply(Self.ready)
            try guest.reply(
              """
              {"v":1,"ok":true,"event":"editor","display":\(display),"package":"notes",
               "inputType":1,"imeOptions":6,"password":false}
              """)
            if display == 17 {
              try guest.expectRequest(["v": 1, "op": "commit", "seq": 1, "text": "new"])
              try guest.reply(#"{"v":1,"ok":true,"event":"applied","seq":1}"#)
            }
            try guest.waitForClose()
          },
          test: { client in
            let probe = await SessionProbe(client: client, port: 3)
            await probe.start()
            #expect(
              await probe.next()
                == .editor(display: 9, package: "notes", inputType: 1, imeOptions: 6, action: nil))
            await probe.reattach()
            #expect(await probe.next() == .lost)
            #expect(
              await probe.next()
                == .editor(display: 17, package: "notes", inputType: 1, imeOptions: 6, action: nil))
            #expect(await probe.session.commit("new", replacing: 0) == 1)
            #expect(await probe.next() == .applied(1))
            await probe.session.stop()
          })
      }
    }
  }

  extension TextInputProtocolTests {
    /// An app that hangs is not a guest that hangs. Dropping the session would type the rest of
    /// a password as raw keys, in Android's layout.
    @Test func aGuestThatWaitsForAnAppIsKept() async throws {
      let (requests, read) = AsyncStream<GuestConnection>.makeStream()
      let (intervals, waiting) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
      try await withGuest(
        script: { guest in
          defer {
            read.finish()
            waiting.finish()
          }
          try guest.expectRequest(["v": 1, "op": "text.attach", "port": 1])
          try guest.reply(Self.ready)
          try guest.reply(#"{"v":1,"ok":true,"event":"idle"}"#)
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 1, "text": "a"])
          read.yield(guest)
          try guest.expectRequest(["v": 1, "op": "commit", "seq": 2, "text": "b"])
          read.yield(guest)
          try guest.waitForClose()
        },
        test: { client in
          let probe = await SessionProbe(client: client, port: 1)
          await probe.session.setWatchdog(patience: .milliseconds(500)) {
            let (interval, advance) = AsyncStream<Void>.makeStream()
            waiting.yield(advance)
            for await _ in interval {}
          }
          await probe.start()
          #expect(await probe.next() == .lost)
          try #require(await probe.session.commit("a", replacing: 0) == 1)
          var frames = requests.makeAsyncIterator()
          let guest = try #require(await frames.next())
          var waits = intervals.makeAsyncIterator()
          // The caret event proves the session handled the preceding busy report.
          for _ in 0..<3 {
            let advance = try #require(await waits.next())
            try await reply(guest, #"{"v":1,"ok":true,"event":"busy"}"#)
            try await reply(guest, #"{"v":1,"ok":true,"event":"caret"}"#)
            try #require(await probe.next() == .caret(nil, .zero))
            advance.finish()
          }
          // The watchdog must have decided to keep the session each time.
          _ = try #require(await waits.next())
          try await reply(guest, #"{"v":1,"ok":true,"event":"applied","seq":1}"#)
          try #require(await probe.next() == .applied(1))
          try #require(await probe.session.commit("b", replacing: 0) == 2)
          try #require(await frames.next() != nil)
          await probe.session.stop()
        })
    }

    // Write on behalf of the fake guest while its own thread reads the next operation.
    private func reply(_ guest: GuestConnection, _ body: String) async throws {
      // On timeout withGuest shuts down the socket, releasing a blocked send.
      try await bounded {
        try await withCheckedThrowingContinuation { continuation in
          Thread.detachNewThread {
            continuation.resume(with: Result { try guest.reply(body) })
          }
        }
      }
    }
  }

  extension TextInputSession {
    fileprivate func setWatchdog(
      patience: Duration, _ wait: @escaping @MainActor () async throws -> Void
    ) {
      self.patience = patience
      waitForWatchdog = { duration in
        #expect(duration == patience)
        try await wait()
      }
      retryDelay = .seconds(30)
    }
  }

  /// Stands where `InputView` does and lets a test wait for what the session tells it.
  @MainActor
  private final class SessionProbe: TextInputSessionDelegate {
    enum Call: Equatable, Sendable {
      case editor(display: Int, package: String, inputType: Int, imeOptions: Int, action: Int?)
      case lost
      case caret(CGRect?, CGSize)
      case applied(UInt64)
      case displaced(UInt64, composing: Bool)
    }

    let session: TextInputSession
    private let calls = AsyncStream.makeStream(of: Call.self)

    init(client: GuestClient, port: Int, hasOwnConnection: Bool = false) {
      session = TextInputSession(
        guest: client, port: port, hasOwnConnection: hasOwnConnection)
      session.delegate = self
    }

    func start() { session.start() }
    func wait(_ delay: Duration) { session.retryDelay = delay }
    func reattach() {
      session.stop()
      session.start()
    }

    /// Let the suite's time limit interrupt a wait for a missing callback.
    func next() async -> Call? {
      var iterator = calls.stream.makeAsyncIterator()
      return await iterator.next()
    }

    private func record(_ call: Call) {
      calls.continuation.yield(call)
    }

    func textInputEditorChanged(
      display: Int, package: String, inputType: Int, imeOptions: Int, action: Int?,
      isPassword: Bool,
      restarted: Bool
    ) {
      record(
        .editor(
          display: display, package: package, inputType: inputType, imeOptions: imeOptions,
          action: action))
    }
    func textInputEditorLost() { record(.lost) }
    func textInputTakesRawPassword(_ takes: Bool) { rawPasswords.append(takes) }
    var rawPasswords: [Bool] = []
    func textInputCaretMoved(to caret: CGRect?, displaySize: CGSize) {
      record(.caret(caret, displaySize))
    }
    func textInputApplied(through sequence: UInt64) { record(.applied(sequence)) }
    func textInputDisplaced(through sequence: UInt64, composing: Bool) {
      record(.displaced(sequence, composing: composing))
    }
  }
#endif
