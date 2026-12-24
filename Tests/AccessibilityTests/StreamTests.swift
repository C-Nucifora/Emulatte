import AppKit
import PlayerCore
import Testing

@testable import AccessibilityBridge

@MainActor
@Suite("Accessibility streams", .timeLimit(.minutes(1)))
struct StreamTests {
  @Test func reopensAfterGuestDisconnectAndCancelsWhenBothFeaturesStop() async {
    let (events, sink) = AsyncStream.makeStream(of: String.self)
    var first = true
    let stream = AccessibilityStream {
      sink.yield("opened")
      if first {
        first = false
        // GuestClient returns normally on a session disconnected event.
        return
      }
      let (idle, _) = AsyncStream.makeStream(of: Void.self)
      for await _ in idle {}
      if Task.isCancelled { sink.yield("cancelled") }
    }
    defer { stream.stop() }
    var iterator = events.makeAsyncIterator()
    stream.update(voiceOver: false, switchControl: true)
    let opened = await iterator.next()
    let reopened = await iterator.next()
    #expect(opened == "opened")
    #expect(reopened == "opened")
    stream.update(voiceOver: false, switchControl: false)
    let cancelled = await iterator.next()
    #expect(cancelled == "cancelled")
  }

  @Test func runsOneStreamWhileEitherSettingIsEnabled() async {
    let (events, sink) = AsyncStream.makeStream(of: Bool.self)
    let stream = AccessibilityStream {
      sink.yield(true)
      defer { sink.yield(false) }
      let (idle, _) = AsyncStream.makeStream(of: Void.self)
      for await _ in idle {}
    }
    defer { stream.stop() }
    var iterator = events.makeAsyncIterator()
    stream.update(voiceOver: false, switchControl: false)
    stream.update(voiceOver: true, switchControl: false)
    let started = await iterator.next()
    #expect(started == true)
    stream.update(voiceOver: true, switchControl: true)
    stream.update(voiceOver: false, switchControl: true)
    stream.setPaused(true)
    let paused = await iterator.next()
    #expect(paused == false)
    stream.setPaused(false)
    let restarted = await iterator.next()
    #expect(restarted == true)
    stream.update(voiceOver: false, switchControl: false)
    let stopped = await iterator.next()
    #expect(stopped == false)
  }

  @Test func confirmsFieldFocusBeforeTypingAndClearsOnLock() async throws {
    let host = NSView(frame: .zero)
    let tree = AccessibilityTree(host: host) { DisplayGeometry(video: .zero, pixels: .zero) }
    tree.post = { _, _ in }
    let (events, sink) = AsyncStream.makeStream(of: Bool.self)
    let mirror = DisplayMirror(
      tree: tree, perform: { request in
        #expect(request.action == .named("focus"))
      }, announce: { _, _ in Issue.record("Spoke after lock.") })
    defer { mirror.clear() }
    mirror.setTyping = { sink.yield($0) }
    func field(seq: Int, focus: String) throws -> GuestAccessibilityEvent {
      let json = """
        {"seq":\(seq),"roots":[1],"focus":\(focus),"truncated":false,"nodes":[
        {"id":1,"role":"textField","bounds":[0,0,40,40],"children":[],"actions":["focus"]}]}
        """
      return .snapshot(try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8)))
    }
    mirror.receive(try field(seq: 1, focus: "null"))
    let element = try #require(tree.roots.first)
    element.setAccessibilityFocused(true)
    mirror.receive(try field(seq: 2, focus: "1"))
    var iterator = events.makeAsyncIterator()
    let focused = await iterator.next()
    #expect(focused == true)
    mirror.receive(try field(seq: 3, focus: "null"))
    let blurred = await iterator.next()
    #expect(blurred == false)
    mirror.receive(.announce(text: "Hidden", highPriority: true))
    mirror.receive(.locked)
    #expect(tree.roots.isEmpty)
    #expect(tree.focusedElement == nil)
    mirror.receive(try field(seq: 4, focus: "1"))
    #expect(tree.roots.first !== element)
    mirror.receive(.disconnected)
    #expect(tree.roots.isEmpty)
  }

  @Test func rechecksQueuedEditsAndAcceptsFocusWithoutANewSnapshot() async throws {
    let host = NSView(frame: .zero)
    let tree = AccessibilityTree(host: host) { DisplayGeometry(video: .zero, pixels: .zero) }
    tree.post = { _, _ in }
    let (events, sink) = AsyncStream.makeStream(of: Bool.self)
    var sent: [GuestAccessibilityAction] = []
    var typing = false
    let mirror = DisplayMirror(
      tree: tree, perform: { request in
        sent.append(request.action)
        if request.action == .named("setSelection") { sink.yield(typing) }
      }, announce: { _, _ in Issue.record("Unexpected announcement.") })
    defer { mirror.clear() }
    mirror.setTyping = { typing = $0 }
    func field(seq: Int, truncated: Bool) throws -> GuestAccessibilityEvent {
      let json = """
        {"seq":\(seq),"roots":[1],"focus":1,"truncated":\(truncated),"nodes":[
        {"id":1,"role":"textArea","bounds":[0,0,40,40],"children":[],"value":"a",
         "actions":["a11yFocus","focus","setText","setSelection"]}]}
        """
      return .snapshot(try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8)))
    }
    mirror.receive(try field(seq: 1, truncated: false))
    let element = try #require(tree.roots.first as? AndroidElement)
    tree.send(ElementAction(element: element.state, action: .named("a11yFocus")))
    element.setAccessibilityValue("b")
    // The sender cannot start until this main actor turn yields.
    mirror.receive(try field(seq: 2, truncated: true))
    element.setAccessibilitySelectedTextRange(NSRange(location: 0, length: 1))
    var iterator = events.makeAsyncIterator()
    let afterReveal = await iterator.next()
    #expect(afterReveal == false)
    #expect(sent == [.named("a11yFocus"), .named("setSelection")])
    element.setAccessibilityFocused(true)
    element.setAccessibilitySelectedTextRange(NSRange(location: 1, length: 0))
    let afterFocus = await iterator.next()
    #expect(afterFocus == true)
    #expect(!sent.contains(.named("setText")))
  }

  @Test func dropsQueuedActionsOnceAnotherWindowHasTheKeyboard() async throws {
    let host = NSView(frame: .zero)
    let tree = AccessibilityTree(host: host) { DisplayGeometry(video: .zero, pixels: .zero) }
    tree.post = { _, _ in }
    let (events, sink) = AsyncStream.makeStream(of: String.self)
    var isKey = true
    tree.canAct = { _ in
      if !isKey { sink.yield("refused") }
      return isKey
    }
    let mirror = DisplayMirror(
      tree: tree, perform: { request in
        sink.yield(request.text ?? "press")
        // The person switches windows while Android works on the first press.
        if request.text == nil { isKey = false }
      }, announce: { _, _ in Issue.record("Unexpected announcement.") })
    defer { mirror.clear() }
    let json = """
      {"seq":1,"roots":[1],"focus":null,"truncated":false,"nodes":[
      {"id":1,"role":"textField","bounds":[0,0,40,40],"children":[],
       "actions":["click","setText"]}]}
      """
    mirror.receive(
      .snapshot(try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))))
    let field = try #require(tree.roots.first as? AndroidElement)
    #expect(field.accessibilityPerformPress())
    field.setAccessibilityValue("late")
    var iterator = events.makeAsyncIterator()
    let first = await iterator.next()
    let second = await iterator.next()
    #expect(first == "press")
    #expect(second == "refused")
  }

  @Test func coalescesAnnouncementsWithoutLosingPriority() async {
    let host = NSView(frame: .zero)
    let tree = AccessibilityTree(host: host) { DisplayGeometry(video: .zero, pixels: .zero) }
    let (spoken, sink) = AsyncStream.makeStream(of: Bool.self)
    let mirror = DisplayMirror(
      tree: tree, perform: { _ in },
      announce: { text, high in sink.yield(text == "Done" && high) })
    defer { mirror.clear() }
    mirror.receive(.announce(text: "Starting", highPriority: true))
    mirror.receive(.announce(text: "Done", highPriority: false))
    var iterator = spoken.makeAsyncIterator()
    let received = await iterator.next()
    #expect(received == true)
  }

  @Test func waitsForLiveRegionEventsAndDropsOldProxiesOnReconnect() async throws {
    let host = NSView(frame: .zero)
    let tree = AccessibilityTree(host: host) { DisplayGeometry(video: .zero, pixels: .zero) }
    tree.post = { _, _ in }
    let (spoken, sink) = AsyncStream.makeStream(of: Bool.self)
    let mirror = DisplayMirror(
      tree: tree, perform: { _ in Issue.record("An old proxy acted on a new watch.") },
      announce: { text, high in sink.yield(text == "Update" && !high) })
    defer { mirror.clear() }
    func region(_ seq: Int) throws -> GuestAccessibilityEvent {
      let json = """
        {"seq":\(seq),"roots":[7],"focus":null,"truncated":false,"nodes":[
         {"id":7,"role":"button","bounds":[0,0,40,40],"children":[],
          "live":"assertive","label":"Step \(seq)","actions":["click"]}]}
        """
      return .snapshot(try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8)))
    }
    mirror.receive(try region(8))
    let old = try #require(tree.roots.first)
    mirror.receive(try region(9))
    #expect(tree.roots.first === old)
    mirror.receive(.announce(text: "Update", highPriority: false))
    var iterator = spoken.makeAsyncIterator()
    let guestOnly = await iterator.next()
    #expect(guestOnly == true)
    mirror.receive(.disconnected)
    mirror.receive(.ready)
    mirror.receive(try region(1))
    #expect(tree.roots.count == 1)
    #expect(tree.roots.first !== old)
    #expect(!old.accessibilityPerformPress())
  }

  @Test func dropsSpeechUntilTheFirstUnlockedSnapshot() async throws {
    let host = NSView(frame: .zero)
    let tree = AccessibilityTree(host: host) { DisplayGeometry(video: .zero, pixels: .zero) }
    let (spoken, sink) = AsyncStream.makeStream(of: Bool.self)
    let mirror = DisplayMirror(
      tree: tree, perform: { _ in },
      announce: { text, high in sink.yield(text == "Ready" && !high) })
    defer { mirror.clear() }
    mirror.receive(.announce(text: "Pending", highPriority: true))
    mirror.receive(.locked)
    mirror.receive(.announce(text: "Hidden", highPriority: true))
    let empty = #"{"seq":2,"roots":[],"focus":null,"truncated":false,"nodes":[]}"#
    let snapshot = try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(empty.utf8))
    mirror.receive(.snapshot(snapshot))
    mirror.receive(.announce(text: "Ready", highPriority: false))
    var iterator = spoken.makeAsyncIterator()
    let received = await iterator.next()
    #expect(received == true)
  }
}
