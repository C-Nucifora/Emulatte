import Foundation
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

private let initialSize = VirtualWindowGeometry(width: 2, height: 2, density: 240)

/// Feed exact reads independently on the two streams. An empty queue blocks until send or EOF.
private final class WindowPeer: VirtualDeviceSocket, VirtualFrameSocket {
  private let queue = Mutex<[Data]>([])
  private let closed = Mutex(false)
  private let available = DispatchSemaphore(value: 0)
  private let writes = AsyncStream.makeStream(of: Data.self)
  private let reads = AsyncStream.makeStream(of: Int.self)

  var isCancelled: Bool { closed.withLock { $0 } }
  func connect(path: String) {}

  func cancel() {
    closed.withLock { $0 = true }
    available.signal()
    writes.continuation.finish()
    reads.continuation.finish()
  }

  func read(_ size: Int) throws -> Data {
    reads.continuation.yield(size)
    available.wait()
    guard !isCancelled else { throw POSIXError(.ECONNRESET) }
    let bytes = queue.withLock { $0.removeFirst() }
    guard bytes.count == size else { throw POSIXError(.EIO) }
    return bytes
  }

  func write(_ data: Data) throws {
    guard !isCancelled else { throw POSIXError(.EPIPE) }
    writes.continuation.yield(data)
  }

  func send(_ data: Data) {
    queue.withLock { $0.append(data) }
    available.signal()
  }

  func reply(_ fields: String, ok: Bool = true) {
    let body = Data(#"{"v":1,"ok":\#(ok),\#(fields)}"#.utf8)
    send(withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) })
    send(body)
  }

  @MainActor @discardableResult
  func expect(_ operation: String) async throws -> [String: Any] {
    let bytes = try await bounded { [writes] in
      try #require(await writes.stream.first { _ in true })
    }
    let message = try #require(
      try JSONSerialization.jsonObject(with: bytes.dropFirst(4)) as? [String: Any])
    try #require(message["op"] as? String == "vdm." + operation)
    return message
  }

  func waitForRead(_ size: Int) async throws {
    try await bounded { [reads] in
      guard await reads.stream.first(where: { $0 == size }) != nil else { throw CancellationError() }
    }
  }

  func header(
    _ sequence: Int, window: Int64 = 17, generation: Int = 1,
    size: VirtualWindowGeometry = initialSize
  ) {
    reply(
      """
      "event":"FRAME","window":\(window),"generation":\(generation),"sequence":\(sequence),
      "width":\(size.width),"height":\(size.height),"format":"RGBA8888","resource":0,"bytes":16
      """)
  }

  @MainActor
  func draw(
    _ sequence: Int, window: Int64 = 17, generation: Int = 1,
    size: VirtualWindowGeometry = initialSize, blank: Bool = false
  ) async throws {
    header(sequence, window: window, generation: generation, size: size)
    try await waitForRead(16)
    try await finishDraw(sequence, generation: generation, blank: blank)
  }

  @MainActor
  func finishDraw(_ sequence: Int, generation: Int = 1, blank: Bool = false) async throws {
    var bytes = Data(count: 16)
    if !blank { bytes[14] = 42 }
    send(bytes)
    let release = try await expect("release")
    #expect(release["sequence"] as? Int == sequence)
    #expect(release["generation"] as? Int == generation)
    // The next header read starts after the owner queues delivery on the main queue.
    try await waitForRead(4)
    try await bounded { @MainActor in
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
    }
  }
}

@MainActor
private final class Lab {
  let control = WindowPeer()
  let original = WindowPeer()
  let replacement = WindowPeer()
  let other = WindowPeer()
  let otherAddress = #""window":18,"generation":2,"display":6"#
  let session = UUID()
  let events = AsyncStream.makeStream(of: VirtualWindowCoordinator.Event.self)
  let coordinator: VirtualWindowCoordinator
  var first: VirtualWindowID { VirtualWindowID(session: session, window: 17, generation: 1) }
  var second: VirtualWindowID { VirtualWindowID(session: session, window: 17, generation: 2) }

  init(onAttach: @escaping (VirtualWindowID) -> Void = { _ in }) {
    let path = "/tmp/\(session)/vsock.sock"
    let client = VirtualDeviceControl(
      path: path, features: { ["vdm"] }, makeSocket: { [control] in control })
    coordinator = VirtualWindowCoordinator(control: client, path: path) {
      [original, replacement, other] id in
      onAttach(id)
      if id.window == 18 { return other }
      return id.generation == 1 ? original : replacement
    }
  }

  func start(
    onEvent: @escaping (VirtualWindowCoordinator.Event) throws -> Void = { _ in }
  ) -> Task<Void, any Error> {
    Task {
      defer { events.continuation.finish() }
      try await coordinator.run { [events] event in
        events.continuation.yield(event)
        do {
          try onEvent(event)
        } catch {
          Issue.record(error)
        }
      }
    }
  }

  func next() async throws -> VirtualWindowCoordinator.Event {
    try await bounded { [events] in
      try #require(await events.stream.first { _ in true })
    }
  }

  func expect(_ event: VirtualDeviceEvent) async throws {
    guard case .control(let actual) = try await next() else {
      Issue.record("Expected control event \(event)")
      throw VirtualDeviceError.invalidReply
    }
    try #require(actual == event)
  }

  func expectBlank(_ id: VirtualWindowID) async throws {
    guard case .blank(id) = try await next() else {
      Issue.record("Expected blank for \(id)")
      throw VirtualDeviceError.invalidReply
    }
  }

  func expectPicture(_ id: VirtualWindowID, sequence: Int64 = 1) async throws {
    guard case .present(let frame) = try await next() else {
      Issue.record("Expected a picture")
      throw VirtualDeviceError.invalidReply
    }
    #expect(frame.id == id && frame.sequence == sequence)
    #expect(frame.bgra[12] == 42)
    #expect(coordinator.acceptsInput(for: id))
  }

  func reply(_ request: Int, generation: Int = 1) {
    control.reply(
      #""request":\#(request),"window":17,"generation":\#(generation),"display":5"#)
  }

  func reject(_ request: Int) {
    control.reply(#""request":\#(request),"error":"rejected""#, ok: false)
  }

  func top(_ package: String = "app", activity: String = "A", generation: Int = 1) {
    control.reply(
      """
      "event":"top","window":17,"generation":\(generation),"display":5,
      "package":"\(package)","activity":"\(activity)"
      """)
  }

  func open() async throws {
    try await control.expect("session")
    control.reply(#""event":"ready","session":"\#(session)","association":1,"device":2"#)
    try await expect(.ready(session: session, association: 1, device: 2))
    try coordinator.open(
      window: 17, package: "app", activity: "Listed", geometry: initialSize, ime: .hide)
    try await control.expect("open")
  }

  func bind(
    _ id: VirtualWindowID, peer: WindowPeer, size: VirtualWindowGeometry = initialSize,
    display: Int32 = 5
  ) async throws {
    try await expect(.bind(id, geometry: size, display: display))
    #expect(!coordinator.acceptsInput(for: id))
    let request = try await peer.expect("frames")
    #expect(request["generation"] as? Int64 == id.generation)
    peer.reply(#""event":"ready","window":\#(id.window),"generation":\#(id.generation)"#)
  }

  func launch() async throws {
    try await open()
    reply(1)
    try await bind(first, peer: original)
    let request = try await control.expect("launch")
    #expect(request["activity"] as? String == "Listed")
  }

  func place() async throws {
    try await launch()
    reply(2)
    top()
    try await expect(.launched(first))
    try await expect(.top(first, package: "app", activity: "A"))
    try await original.draw(1)
    try await expectPicture(first)
  }

  func placeOther() async throws -> VirtualWindowID {
    let id = VirtualWindowID(session: session, window: 18, generation: 2)
    try coordinator.open(
      window: id.window, package: "other", activity: "B", geometry: initialSize, ime: .hide)
    try await control.expect("open")
    control.reply(#""request":3,\#(otherAddress)"#)
    try await bind(id, peer: other, display: 6)
    try await control.expect("launch")
    control.reply(#""request":4,\#(otherAddress)"#)
    control.reply(#""event":"top",\#(otherAddress),"package":"other","activity":"B""#)
    try await expect(.launched(id))
    try await expect(.top(id, package: "other", activity: "B"))
    try await other.draw(1, window: id.window, generation: 2)
    try await expectPicture(id)
    return id
  }

  func resize() async throws {
    try coordinator.send(.resize(initialSize), to: first)
    try await control.expect("resize")
    reply(3, generation: 2)
    try await expect(.retire(first))
    try await bind(second, peer: replacement)
  }
}

@MainActor
@Suite("Virtual window coordinator", .timeLimit(.minutes(1)))
struct VirtualWindowCoordinatorTests {
  private let key = VirtualWindowCommand.key(.down, keyCode: 29)
  private let touch = VirtualWindowCommand.touch(.down, pointer: 0, x: 1, y: 0)

  @Test func needsAcceptedLaunchMatchingTopAndNonblankPixelsInEitherOrder() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.launch()
    let window = lab.coordinator
    try await lab.original.draw(1, blank: true)
    lab.reply(2)
    lab.top()
    try await lab.expect(.launched(lab.first))
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    #expect(throws: VirtualDeviceError.notBound) { try window.send(key, to: lab.first) }
    try await lab.original.draw(2)
    try await lab.expectPicture(lab.first, sequence: 2)
    try window.send(key, to: lab.first)
    lab.top("other")
    try await lab.expectBlank(lab.first)
    try await lab.expect(.top(lab.first, package: "other", activity: "A"))
    try await lab.control.expect("key")
    #expect(try await lab.control.expect("key")["action"] as? String == "up")
    try await lab.original.draw(3)
    lab.top()
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    #expect(!window.acceptsInput(for: lab.first))
    try await lab.original.draw(4)
    try await lab.expectPicture(lab.first, sequence: 4)
    window.disconnect()
    try await lab.expectBlank(lab.first)
    try await bounded { @MainActor in try await task.value }
  }

  @Test func systemHelpersAndReturnRequireFreshPixelsAndClick() async throws {
    let lab = Lab()
    var focus = VirtualWindowFocus()
    let task = lab.start { event in
      switch event {
      case .blank: focus.active = nil
      case .present(let frame): focus.active = frame.id
      default: break
      }
    }
    defer { task.cancel() }
    try await lab.place()
    let id = lab.first
    let transitions = [
      ("android", "com.android.internal.app.ResolverActivity"),
      ("com.android.intentresolver", "com.android.intentresolver.ChooserActivity"),
      ("com.android.intentresolver", "com.android.intentresolver.ChooserActivityLauncher"),
      ("com.android.documentsui", "com.android.documentsui.picker.PickActivity"),
      (
        "com.android.permissioncontroller",
        "com.android.permissioncontroller.permission.ui.GrantPermissionsActivity"
      ),
      ("app", "Editor"),
    ]
    for (index, (target, name)) in transitions.enumerated() {
      let sequence = index + 2
      try lab.coordinator.send(touch, to: id)
      focus.click(in: id, insideContent: true)
      try #require(focus.canType(in: id))
      try lab.coordinator.send(key, to: id)
      lab.top(target, activity: name)
      try await lab.expectBlank(id)
      try await lab.expect(.top(id, package: target, activity: name))
      #expect(throws: VirtualDeviceError.notBound) { try lab.coordinator.send(touch, to: id) }
      try await lab.control.expect("touch")
      try await lab.control.expect("key")
      #expect(try await lab.control.expect("key")["action"] as? String == "up")
      #expect(try await lab.control.expect("touch")["action"] as? String == "cancel")
      try await lab.original.draw(sequence)
      try #require(lab.coordinator.acceptsInput(for: id))
      try await lab.expectPicture(id, sequence: Int64(sequence))
      #expect(!focus.canType(in: id))
    }
  }

  @Test(arguments: [false, true])
  func anAcceptedFrameCannotCrossAnActivityChange(returningFromOtherApp: Bool) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    if returningFromOtherApp {
      lab.top("other")
      try await lab.expectBlank(lab.first)
      try await lab.expect(.top(lab.first, package: "other", activity: "A"))
    }
    lab.original.header(2)
    try await lab.original.waitForRead(16)
    if returningFromOtherApp {
      lab.top()
      try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    } else {
      let resolver = "com.android.internal.app.ResolverActivity"
      lab.top("android", activity: resolver)
      try await lab.expectBlank(lab.first)
      try await lab.expect(.top(lab.first, package: "android", activity: resolver))
    }
    // The old frame still needs its release, but cannot restore input.
    try await lab.original.finishDraw(2)
    try #require(!lab.coordinator.acceptsInput(for: lab.first))
    try await lab.original.draw(3)
    try await lab.expectPicture(lab.first, sequence: 3)
  }

  @Test func anotherDialogCanOpenBeforeTheAppRedraws() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let resolver = "com.android.internal.app.ResolverActivity"
    lab.top("android", activity: resolver)
    try await lab.expectBlank(lab.first)
    try await lab.expect(.top(lab.first, package: "android", activity: resolver))
    try await lab.original.draw(2)
    try await lab.expectPicture(lab.first, sequence: 2)
    lab.top()
    try await lab.expectBlank(lab.first)
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    let picker = "com.android.documentsui.picker.PickActivity"
    lab.top("com.android.documentsui", activity: picker)
    try await lab.expect(.top(lab.first, package: "com.android.documentsui", activity: picker))
    #expect(!lab.coordinator.acceptsInput(for: lab.first))
    try await lab.original.draw(3)
    try #require(lab.coordinator.acceptsInput(for: lab.first))
    try await lab.expectPicture(lab.first, sequence: 3)
  }

  @Test func unexpectedTopRevokesHelperAccess() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let resolver = "com.android.internal.app.ResolverActivity"
    let unexpected = [
      ("android", "com.android.internal.app.NfcResolverActivity"),
      ("other", resolver),
      ("com.android.intentresolver", "com.android.intentresolver.ChooserActivityExtra"),
      ("com.android.documentsui", "com.android.documentsui.files.FilesActivity"),
      ("com.android.permissioncontroller", "com.android.permissioncontroller.Other"),
    ]
    for (index, (package, activity)) in unexpected.enumerated() {
      let sequence = index * 4 + 2
      lab.top(package, activity: activity)
      try await lab.expectBlank(lab.first)
      try await lab.expect(.top(lab.first, package: package, activity: activity))
      try await lab.original.draw(sequence)
      #expect(!lab.coordinator.acceptsInput(for: lab.first))
      lab.top("android", activity: resolver)
      try await lab.expect(.top(lab.first, package: "android", activity: resolver))
      try await lab.original.draw(sequence + 1)
      #expect(!lab.coordinator.acceptsInput(for: lab.first))
      lab.top()
      try await lab.expect(.top(lab.first, package: "app", activity: "A"))
      // A top event alone cannot restore permission after an unexpected activity.
      lab.top("android", activity: resolver)
      try await lab.expect(.top(lab.first, package: "android", activity: resolver))
      try await lab.original.draw(sequence + 2)
      #expect(!lab.coordinator.acceptsInput(for: lab.first))
      lab.top()
      try await lab.expect(.top(lab.first, package: "app", activity: "A"))
      try await lab.original.draw(sequence + 3)
      try await lab.expectPicture(lab.first, sequence: Int64(sequence + 3))
    }
  }

  @Test func switchingHelpersDiscardsQueuedResizePixels() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let resolver = "com.android.internal.app.ResolverActivity"
    lab.top("android", activity: resolver)
    try await lab.expectBlank(lab.first)
    try await lab.expect(.top(lab.first, package: "android", activity: resolver))
    try lab.coordinator.send(.resize(initialSize), to: lab.first)
    try await lab.control.expect("resize")
    try await lab.original.draw(2)
    let picker = "com.android.documentsui.picker.PickActivity"
    lab.top("com.android.documentsui", activity: picker)
    try await lab.expect(.top(lab.first, package: "com.android.documentsui", activity: picker))
    lab.reject(3)
    try await lab.expect(.rejected(lab.first, .resize))
    #expect(!lab.coordinator.acceptsInput(for: lab.first))
    try await lab.original.draw(3)
    try await lab.expectPicture(lab.first, sequence: 3)
  }

  @Test(arguments: [false, true])
  func helperCannotConfirmLaunch(appTopFirst: Bool) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.launch()
    lab.reply(2)
    try await lab.expect(.launched(lab.first))
    if appTopFirst {
      lab.top()
      try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    } else {
      try await lab.original.draw(1)
    }
    let resolver = "com.android.internal.app.ResolverActivity"
    lab.top("android", activity: resolver)
    try await lab.expect(.top(lab.first, package: "android", activity: resolver))
    try await lab.original.draw(2)
    lab.top()
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    #expect(!lab.coordinator.acceptsInput(for: lab.first))
    try await lab.original.draw(3)
    try await lab.expectPicture(lab.first, sequence: 3)
  }

  @Test func frameAndTopCanPrecedeLaunchReply() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.launch()
    try await lab.original.draw(1)
    lab.top()
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    #expect(!lab.coordinator.acceptsInput(for: lab.first))
    lab.reply(2)
    try await lab.expect(.launched(lab.first))
    try await lab.expectPicture(lab.first)
  }

  @Test func blockFailsOwnLaunchAndOnlyDismissesTickets() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.launch()
    lab.reply(2)
    try await lab.expect(.launched(lab.first))
    for package in ["other", "app"] {
      lab.control.reply(
        """
        "event":"blocked","window":17,"generation":1,"display":5,
        "package":"\(package)","activity":"B","ticket":"ticket"
        """)
      if package == "app" {
        guard case .failed(lab.first, .blocked) = try await lab.next() else {
          Issue.record("Missing blocked launch failure")
          return
        }
      }
      try await lab.expect(.blocked(lab.first, package: package, activity: "B"))
      try await lab.control.expect("dismiss")
    }
    lab.top()
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    try await lab.original.draw(1)
    #expect(!lab.coordinator.acceptsInput(for: lab.first))
    try lab.coordinator.send(.close, to: lab.first)
    try await lab.control.expect("close")
  }

  @Test func releasesBeforeFocusLossPauseAndResizeAndSurfacesRejections() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let window = lab.coordinator
    try window.send(key, to: lab.first)
    try window.setFocused(false, for: lab.first)
    #expect(!window.acceptsInput(for: lab.first))
    try window.setFocused(true, for: lab.first)
    try window.send(touch, to: lab.first)
    try window.setPaused(true)
    #expect(throws: VirtualDeviceError.notBound) { try window.send(key, to: lab.first) }
    try window.setPaused(false)
    try window.send(key, to: lab.first)
    try window.send(.resize(initialSize), to: lab.first)
    #expect(!window.acceptsInput(for: lab.first))
    for (index, action) in ["down", "up", "down", "cancel", "down", "up"].enumerated() {
      let command = try await lab.control.expect((2...3).contains(index) ? "touch" : "key")
      #expect(command["action"] as? String == action)
      lab.reply(index + 3)
    }
    try await lab.control.expect("resize")
    try await lab.original.draw(2)
    lab.reject(9)
    try await lab.expect(.rejected(lab.first, .resize))
    try await lab.expectPicture(lab.first, sequence: 2)
    try window.send(key, to: lab.first)
    try await lab.control.expect("key")
    lab.reject(10)
    try await lab.expect(.rejected(lab.first, .key))
    try window.send(.close, to: lab.first)
    try await lab.control.expect("close")
    lab.reject(11)
    try await lab.expect(.rejected(lab.first, .close))
    #expect(window.acceptsInput(for: lab.first))
  }

  @Test func releaseRetriesRejectedInputBeforeTheReplacementReaderIsReady() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let window = lab.coordinator
    try window.send(key, to: lab.first)
    try window.send(touch, to: lab.first)
    try window.send(.resize(initialSize), to: lab.first)
    for op in ["key", "touch", "key", "touch", "resize"] { try await lab.control.expect(op) }
    lab.reply(3)
    lab.reply(4)
    lab.reject(5)
    lab.reject(6)
    lab.reply(7, generation: 2)
    try await lab.expect(.rejected(lab.first, .key))
    try await lab.expect(.rejected(lab.first, .touch))
    try await lab.expect(.retire(lab.first))
    try await lab.expect(.bind(lab.second, geometry: initialSize, display: 5))
    try await lab.replacement.expect("frames")

    // Reject the session's automatic retry and withhold the reader's ready event.
    try await lab.control.expect("key")
    try await lab.control.expect("touch")
    lab.reject(8)
    lab.reject(9)
    try await lab.expect(.rejected(lab.second, .key))
    try await lab.expect(.rejected(lab.second, .touch))
    #expect(throws: VirtualDeviceError.notBound) { try window.send(key, to: lab.second) }
    try window.send(.releaseInput, to: lab.second)
    // An unrelated open marks the end of the writes queued before ready.
    try window.open(window: 18, package: "other", activity: "B", geometry: initialSize, ime: .hide)
    for (op, action) in [("key", "up"), ("touch", "cancel")] {
      let message = try await lab.control.expect(op)
      #expect(message["window"] as? Int64 == lab.second.window)
      #expect(message["generation"] as? Int64 == lab.second.generation)
      #expect(message["action"] as? String == action)
    }
    try await lab.control.expect("open")

    // Neither another rejection nor reader readiness should start a retry loop.
    lab.reply(10, generation: 2)
    lab.reject(11)
    try await lab.expect(.rejected(lab.second, .touch))
    lab.replacement.reply(#""event":"ready","window":17,"generation":2"#)
    try await lab.replacement.draw(1, generation: 2)
    try await lab.expectPicture(lab.second)
    try window.send(.ime(.hide), to: lab.second)
    try await lab.control.expect("ime")
  }

  @Test(arguments: [false, true])
  func focusLossRetriesRejectedReleasesOnTheirOwnDisplay(upsPending: Bool) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let windows = lab.coordinator
    let a = lab.first
    let b = try await lab.placeOther()
    try windows.setFocused(false, for: b)
    try windows.send(key, to: a)
    try windows.send(touch, to: a)
    if upsPending {
      try windows.send(.key(.up, keyCode: 29), to: a)
      try windows.send(.touch(.up, pointer: 0, x: 0, y: 0), to: a)
    }
    try windows.setFocused(false, for: a)
    try windows.setFocused(true, for: b)
    try windows.send(key, to: b)
    try windows.send(.touch(.down, pointer: 0, x: 0, y: 1), to: b)
    for op in ["key", "touch", "key", "touch", "key", "touch"] {
      try await lab.control.expect(op)
    }
    lab.reply(5)
    lab.reply(6)
    lab.reject(7)
    lab.reject(8)
    try await lab.expect(.rejected(a, .key))
    try await lab.expect(.rejected(a, .touch))

    // The same key and pointer are down on B. Its releases must follow A's retries.
    try windows.setFocused(false, for: b)
    try windows.setFocused(true, for: a)
    try #require(windows.acceptsInput(for: a))
    try windows.send(touch, to: a)
    for id in [a, b] {
      let up = try await lab.control.expect("key")
      let cancel = try await lab.control.expect("touch")
      for message in [up, cancel] {
        #expect(message["window"] as? Int64 == id.window)
        #expect(message["generation"] as? Int64 == id.generation)
      }
      #expect(up["action"] as? String == "up" && up["keyCode"] as? Int == 29)
      #expect(cancel["action"] as? String == "cancel" && cancel["pointer"] as? Int == 0)
      #expect(cancel["x"] as? Int == (id == a ? 1 : 0))
      #expect(cancel["y"] as? Int == (id == a ? 0 : 1))
    }
    let next = try await lab.control.expect("touch")
    #expect(next["window"] as? Int64 == a.window && next["action"] as? String == "down")
  }

  @Test func switchingBackDuringResizeRequiresAFreshClickAndPress() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let windows = lab.coordinator
    let a = lab.first
    let b = try await lab.placeOther()

    func expectInput(_ id: VirtualWindowID, _ op: String, _ action: String) async throws {
      let message = try await lab.control.expect(op)
      #expect(message["window"] as? Int64 == id.window)
      #expect(message["generation"] as? Int64 == id.generation)
      #expect(message["action"] as? String == action)
      if op == "key" { #expect(message["keyCode"] as? Int == 29) }
    }

    // Resign A, click B and return to A before the guest answers either down.
    var focus = VirtualWindowFocus()
    let up = VirtualWindowCommand.key(.up, keyCode: 29)
    try windows.setFocused(false, for: b)
    focus.active = a
    try windows.send(touch, to: a)
    focus.click(in: a, insideContent: true)
    try #require(focus.canType(in: a))
    try windows.send(key, to: a)
    try windows.setFocused(false, for: a)
    try windows.send(.resize(initialSize), to: a)
    try windows.setFocused(true, for: b)
    focus.active = b
    #expect(!focus.canType(in: b))
    try windows.send(touch, to: b)
    focus.click(in: b, insideContent: true)
    #expect(focus.canType(in: b))
    #expect(throws: VirtualDeviceError.invalidArgument) { try windows.send(up, to: b) }
    try windows.setFocused(false, for: b)
    focus.active = nil
    try windows.setFocused(true, for: a)
    #expect(throws: VirtualDeviceError.notBound) { try windows.send(key, to: a) }

    try await expectInput(a, "touch", "down")
    try await expectInput(a, "key", "down")
    try await expectInput(a, "key", "up")
    try await expectInput(a, "touch", "cancel")
    let resize = try await lab.control.expect("resize")
    #expect(resize["window"] as? Int64 == a.window)
    #expect(resize["generation"] as? Int64 == a.generation)
    try await expectInput(b, "touch", "down")
    try await expectInput(b, "touch", "cancel")
    lab.reply(5)
    lab.reply(6)
    lab.reject(7)
    lab.reject(8)
    lab.reject(9)
    try await lab.expect(.rejected(a, .key))
    try await lab.expect(.rejected(a, .touch))
    try await lab.expect(.rejected(a, .resize))

    // The old display survives. Its failed releases must precede the new click.
    try #require(windows.acceptsInput(for: a))
    focus.active = a
    #expect(!focus.canType(in: a))
    #expect(throws: VirtualDeviceError.invalidArgument) { try windows.send(up, to: a) }
    try windows.send(touch, to: a)
    focus.click(in: a, insideContent: true)
    #expect(focus.canType(in: a))
    #expect(throws: VirtualDeviceError.invalidArgument) { try windows.send(up, to: a) }
    try await expectInput(a, "key", "up")
    try await expectInput(a, "touch", "cancel")
    try await expectInput(a, "touch", "down")

    lab.control.reply(#""event":"stopped",\#(lab.otherAddress)"#)
    try await lab.expectBlank(b)
    try await lab.expect(.retire(b))
    try await lab.expect(.stopped(b))
    lab.reject(10)
    lab.reject(11)
    #expect(throws: VirtualDeviceError.staleWindow) { try windows.send(key, to: b) }
    try windows.send(key, to: a)
    try await expectInput(a, "key", "down")
    // Drain the old release replies while the new press and contact are held.
    for request in 12...15 { lab.reply(request) }
    lab.top()
    try await lab.expect(.top(a, package: "app", activity: "A"))
    try windows.send(.close, to: a)
    try await expectInput(a, "key", "up")
    try await expectInput(a, "touch", "cancel")
    let close = try await lab.control.expect("close")
    #expect(close["window"] as? Int64 == a.window)
    for request in 16...18 { lab.reply(request) }
    try await lab.expectBlank(a)
    try await lab.expect(.retire(a))
    try await lab.expect(.closed(a))
  }

  @Test func rejectedAutomaticCloseDoesNotRestoreAnEmptyDisplay() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    lab.control.reply(#""event":"empty","window":17,"generation":1,"display":5"#)
    try await lab.expectBlank(lab.first)
    try await lab.expect(.empty(lab.first))
    try await lab.control.expect("close")
    lab.reject(3)
    try await lab.expect(.rejected(lab.first, .close))
    try await lab.original.draw(2)
    #expect(!lab.coordinator.acceptsInput(for: lab.first))
    lab.control.reply(#""event":"stopped","window":17,"generation":1,"display":5"#)
    try await lab.expect(.retire(lab.first))
    try await lab.expect(.stopped(lab.first))
    #expect(throws: VirtualDeviceError.staleWindow) {
      try lab.coordinator.send(.close, to: lab.first)
    }
  }

  @Test func openAndLaunchRejectionsCannotEnableInput() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.open()
    lab.reject(1)
    try await lab.expect(.openRejected(window: 17))
    let window = lab.coordinator
    try window.open(
      window: 17, package: "app", activity: "Listed", geometry: initialSize, ime: .hide)
    try await lab.control.expect("open")
    lab.reply(2)
    try await lab.bind(lab.first, peer: lab.original)
    try await lab.control.expect("launch")
    lab.reject(3)
    try await lab.expect(.rejected(lab.first, .launch))
    lab.top()
    try await lab.expect(.top(lab.first, package: "app", activity: "A"))
    try await lab.original.draw(1)
    #expect(throws: VirtualDeviceError.notBound) { try window.send(touch, to: lab.first) }
    #expect(throws: VirtualDeviceError.invalidArgument) {
      try window.send(.launch(activity: "Again"), to: lab.first)
    }
  }

  @Test(arguments: [false, true])
  func resizeDrainsOldReaderAndRequiresFreshPixels(eofFirst: Bool) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let window = lab.coordinator
    let resized = VirtualWindowGeometry(width: 4, height: 1, density: 320)
    try window.send(.resize(resized), to: lab.first)
    try await lab.control.expect("resize")
    if eofFirst {
      lab.original.cancel()
    } else {
      lab.original.header(2)
      try await lab.original.waitForRead(16)
    }
    lab.reply(3, generation: 2)
    try await lab.expect(.retire(lab.first))
    try await lab.bind(lab.second, peer: lab.replacement, size: resized)
    #expect(throws: VirtualDeviceError.staleWindow) { try window.send(key, to: lab.first) }
    #expect(throws: VirtualDeviceError.notBound) { try window.send(key, to: lab.second) }
    if !eofFirst {
      lab.original.send(Data(repeating: 1, count: 16))
      let release = try await lab.original.expect("release")
      #expect(release["generation"] as? Int == 1)
      #expect(release["sequence"] as? Int == 2)
    }
    try await lab.replacement.draw(1, generation: 2, size: resized, blank: true)
    try #require(window.acceptsInput(for: lab.second))
    guard case .present(let frame) = try await lab.next() else {
      Issue.record("Expected solid app content after resize")
      return
    }
    #expect(frame.id == lab.second && frame.bgra[12] == 0)
    try window.send(.close, to: lab.second)
    try await lab.control.expect("close")
    lab.reply(4, generation: 2)
    try await lab.expectBlank(lab.second)
    try await lab.expect(.retire(lab.second))
    try await lab.expect(.closed(lab.second))
    window.disconnect()
    try await bounded { @MainActor in try await task.value }
    #expect(lab.original.isCancelled && lab.replacement.isCancelled)
  }

  @Test func topMismatchEndsResizeContinuity() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    try await lab.resize()
    lab.top("other", generation: 2)
    try await lab.expectBlank(lab.first)
    try await lab.expect(.top(lab.second, package: "other", activity: "A"))
    lab.top(generation: 2)
    try await lab.expect(.top(lab.second, package: "app", activity: "A"))
    try await lab.replacement.draw(1, generation: 2, blank: true)
    #expect(!lab.coordinator.acceptsInput(for: lab.second))
    try await lab.replacement.draw(2, generation: 2)
    try await lab.expectPicture(lab.second, sequence: 2)
  }

  @Test func closeAfterResizeClearsRetainedPictureEvenOnRejection() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    try await lab.resize()
    try lab.coordinator.send(.close, to: lab.second)
    try await lab.control.expect("close")
    lab.reject(4)
    try await lab.expectBlank(lab.first)
    try await lab.expect(.rejected(lab.second, .close))
    try await lab.replacement.draw(1, generation: 2, blank: true)
    #expect(!lab.coordinator.acceptsInput(for: lab.second))
  }

  @Test func disconnectDuringRetirementClearsRetainedPicture() async throws {
    let lab = Lab()
    let task = lab.start { event in
      if case .control(.retire(lab.first)) = event { lab.coordinator.disconnect() }
    }
    defer { task.cancel() }
    try await lab.place()
    try lab.coordinator.send(.resize(initialSize), to: lab.first)
    try await lab.control.expect("resize")
    lab.reply(3, generation: 2)
    try await lab.expect(.retire(lab.first))
    try await lab.expectBlank(lab.first)
    try await lab.expect(.retire(lab.second))
    try await lab.expect(.disconnected)
    try await bounded { @MainActor in try await task.value }
  }

  enum PayloadFailure: CaseIterable {
    case replacement, retiredBeforePresent, retiredAfterPresent
  }

  @Test(arguments: PayloadFailure.allCases)
  func failedPayloadOnlyBlanksTheDisplayedGeneration(_ failure: PayloadFailure) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    lab.original.header(2)
    try await lab.original.waitForRead(16)
    try await lab.resize()
    if failure == .retiredAfterPresent {
      try await lab.replacement.draw(1, generation: 2)
      try await lab.expectPicture(lab.second)
    }
    if failure == .replacement {
      lab.replacement.header(1, generation: 2)
      try await lab.replacement.waitForRead(16)
      lab.replacement.cancel()
    } else {
      lab.original.cancel()
    }
    if failure != .retiredAfterPresent { try await lab.expectBlank(lab.first) }
    guard case .failed(let id, .transport) = try await lab.next() else {
      Issue.record("Expected the interrupted payload to fail")
      return
    }
    #expect(id == (failure == .replacement ? lab.second : lab.first))
    #expect(lab.coordinator.acceptsInput(for: lab.second) == (failure == .retiredAfterPresent))
  }

  enum TerminalEvent: CaseIterable {
    case closed, stopped, stoppedDuringResize
  }

  @Test(arguments: TerminalEvent.allCases)
  func reopenFromRetirementSurvivesTerminalEvent(_ terminal: TerminalEvent) async throws {
    let lab = Lab()
    let window = lab.coordinator
    let task = lab.start { event in
      if case .blank(lab.first) = event {
        #expect(throws: VirtualDeviceError.staleWindow) {
          try window.setFocused(false, for: lab.first)
        }
      }
      if case .control(.retire(lab.first)) = event {
        try window.open(
          window: 17, package: "app", activity: "Listed", geometry: initialSize, ime: .hide)
      }
    }
    defer { task.cancel() }
    try await lab.place()
    if terminal == .stoppedDuringResize {
      try window.send(.resize(initialSize), to: lab.first)
      try await lab.control.expect("resize")
    }
    if terminal != .closed {
      lab.control.reply(#""event":"stopped","window":17,"generation":1,"display":5"#)
    } else {
      try window.send(.close, to: lab.first)
      try await lab.control.expect("close")
      lab.reply(3)
    }
    if terminal != .stoppedDuringResize { try await lab.expectBlank(lab.first) }
    try await lab.expect(.retire(lab.first))
    if terminal == .stoppedDuringResize {
      try await lab.expectBlank(lab.first)
      lab.reject(3)
    }
    try await lab.expect(terminal == .closed ? .closed(lab.first) : .stopped(lab.first))
    try await lab.control.expect("open")
    lab.reply(terminal == .stopped ? 3 : 4, generation: 2)
    try await lab.expect(.bind(lab.second, geometry: initialSize, display: 5))
    try window.setFocused(false, for: lab.second)
    try window.send(.close, to: lab.second)
    #expect(try await lab.control.expect("close")["generation"] as? Int == 2)
  }

  @Test(arguments: [true, false])
  func closeFromBindOnlyAttachesIfRejected(_ accepted: Bool) async throws {
    var attached: [VirtualWindowID] = []
    let lab = Lab { attached.append($0) }
    let task = lab.start { event in
      if case .control(.bind(let id, _, _)) = event {
        try lab.coordinator.send(.close, to: id)
      }
    }
    defer { task.cancel() }
    try await lab.open()
    lab.reply(1)
    try await lab.expect(.bind(lab.first, geometry: initialSize, display: 5))
    try await lab.control.expect("close")
    if accepted {
      lab.reply(2)
      try await lab.expect(.retire(lab.first))
      try await lab.expect(.closed(lab.first))
      #expect(attached.isEmpty)
    } else {
      lab.reject(2)
      try await lab.expect(.rejected(lab.first, .close))
      try await lab.original.expect("frames")
      #expect(attached == [lab.first])
      lab.original.reply(#""event":"ready","window":17,"generation":1"#)
      try await lab.control.expect("launch")
    }
  }

  @Test func frameEOFUnbindsBeforeSynchronousClose() async throws {
    let lab = Lab()
    let task = lab.start { event in
      if case .blank(lab.first) = event {
        try lab.coordinator.send(.close, to: lab.first)
      }
    }
    defer { task.cancel() }
    try await lab.place()
    try lab.coordinator.send(key, to: lab.first)
    try await lab.control.expect("key")
    lab.reply(3)
    lab.original.cancel()
    try await lab.expectBlank(lab.first)
    #expect(try await lab.control.expect("key")["action"] as? String == "up")
    try await lab.control.expect("close")
  }

  @Test func rejectedAutomaticCloseUnbindsAfterFrameEOF() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    try lab.coordinator.send(touch, to: lab.first)
    try await lab.control.expect("touch")
    lab.reply(3)
    lab.control.reply(#""event":"empty","window":17,"generation":1,"display":5"#)
    try await lab.expectBlank(lab.first)
    try await lab.expect(.empty(lab.first))
    try await lab.control.expect("close")
    lab.original.header(2)
    try await lab.original.waitForRead(16)
    lab.original.cancel()
    guard case .failed(lab.first, .transport) = try await lab.next() else {
      Issue.record("Expected a partial read failure")
      return
    }
    lab.reject(4)
    try await lab.expect(.rejected(lab.first, .close))
    try lab.coordinator.send(.close, to: lab.first)
    #expect(try await lab.control.expect("touch")["action"] as? String == "cancel")
    try await lab.control.expect("close")
  }

  @Test func closeDuringResizeSkipsBindAndCanRetryRejectedClose() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let window = lab.coordinator
    try window.send(.resize(initialSize), to: lab.first)
    try window.send(.close, to: lab.first)
    try await lab.control.expect("resize")
    lab.original.cancel()
    try await lab.expectBlank(lab.first)
    lab.reply(3, generation: 2)
    try await lab.expect(.retire(lab.first))
    #expect(try await lab.control.expect("close")["generation"] as? Int == 2)
    lab.reject(4)
    try await lab.expect(.rejected(lab.second, .close))
    #expect(!window.acceptsInput(for: lab.second))
    try window.send(.close, to: lab.second)
    try await lab.control.expect("close")
    lab.reply(5, generation: 2)
    try await lab.expect(.closed(lab.second))
  }

  @Test func idleEOFReleasesAndRequestsOneStaticRedraw() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let window = lab.coordinator
    try window.send(touch, to: lab.first)
    try await lab.control.expect("touch")
    lab.original.cancel()
    try await lab.expectBlank(lab.first)
    #expect(!window.acceptsInput(for: lab.first))
    #expect(try await lab.control.expect("touch")["action"] as? String == "cancel")
    let resize = try await lab.control.expect("resize")
    #expect(resize["width"] as? Int == initialSize.width)
    #expect(resize["height"] as? Int == initialSize.height)
    #expect(resize["density"] as? Int == initialSize.density)
    lab.reply(3)
    lab.reply(4)
    lab.reply(5, generation: 2)
    try await lab.expect(.retire(lab.first))
    try await lab.bind(lab.second, peer: lab.replacement)
    try await lab.replacement.draw(1, generation: 2, blank: true)
    #expect(!window.acceptsInput(for: lab.second))
    try await lab.replacement.draw(2, generation: 2)
    try await lab.expectPicture(lab.second, sequence: 2)
    lab.replacement.cancel()
    try await lab.expectBlank(lab.second)
    guard case .failed(lab.second, .frame(.ended)) = try await lab.next() else {
      Issue.record("Expected a failure on a second EOF")
      return
    }
    try window.send(.close, to: lab.second)
    try await lab.control.expect("close")
  }

  @Test func failedPayloadIsNotAnIdleDisconnect() async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    lab.original.header(2)
    try await lab.original.waitForRead(16)
    lab.original.cancel()
    try await lab.expectBlank(lab.first)
    guard case .failed(lab.first, .transport) = try await lab.next() else {
      Issue.record("Expected a partial read failure")
      return
    }
    try lab.coordinator.send(.close, to: lab.first)
    try await lab.control.expect("close")
  }

  enum SessionEnd: CaseIterable {
    case locked, controlEOF, disconnect
  }

  @Test(arguments: SessionEnd.allCases)
  func sessionEndClearsBothDisplaysDuringResize(_ end: SessionEnd) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    let other = try await lab.placeOther()
    let windows = lab.coordinator
    let resized = VirtualWindowID(session: lab.session, window: 17, generation: 3)

    // The old picture stays visible while both generations wait for pixels.
    lab.original.header(2)
    try await lab.original.waitForRead(16)
    try windows.send(.resize(initialSize), to: lab.first)
    try await lab.control.expect("resize")
    lab.reply(5, generation: 3)
    try await lab.expect(.retire(lab.first))
    try await lab.bind(resized, peer: lab.replacement)
    lab.replacement.header(1, generation: 3)
    try await lab.replacement.waitForRead(16)

    try windows.send(touch, to: other)
    try windows.send(key, to: other)
    for op in ["touch", "key"] {
      let down = try await lab.control.expect(op)
      #expect(down["window"] as? Int64 == other.window)
      #expect(down["generation"] as? Int64 == other.generation)
      #expect(down["action"] as? String == "down")
    }
    lab.other.header(2, window: other.window, generation: 2)
    try await lab.other.waitForRead(16)
    #expect(!lab.original.isCancelled)
    #expect(windows.acceptsInput(for: other))

    switch end {
    case .locked:
      lab.control.reply(#""error":"locked""#, ok: false)
      let result = try await bounded { @MainActor in await task.result }
      #expect(throws: VirtualDeviceError.locked) { try result.get() }
    case .controlEOF:
      lab.control.cancel()
      let result = try await bounded { @MainActor in await task.result }
      #expect(throws: VirtualDeviceError.disconnected) { try result.get() }
    case .disconnect:
      windows.disconnect()
      try await bounded { @MainActor in try await task.value }
    }

    // Window order is unspecified. Only the two displayed copies should be blanked.
    var blanks = Set([lab.first, other])
    var retirements = Set([resized, other])
    while !blanks.isEmpty || !retirements.isEmpty {
      switch try await lab.next() {
      case .blank(let id): try #require(blanks.remove(id) != nil)
      case .control(.retire(let id)): try #require(retirements.remove(id) != nil)
      default:
        Issue.record("Expected both pictures to clear and both active generations to retire")
        return
      }
    }
    try await lab.expect(.disconnected)
    for await event in lab.events.stream {
      Issue.record("Unexpected event after disconnect: \(event)")
    }
    for peer in [lab.control, lab.original, lab.replacement, lab.other] {
      #expect(peer.isCancelled)
    }
    for id in [lab.first, resized, other] {
      #expect(!windows.acceptsInput(for: id))
      #expect(throws: VirtualDeviceError.staleWindow) { try windows.send(key, to: id) }
    }
  }

  @Test(arguments: [false, true])
  func terminalLossAbortsCurrentAndRetiredPayloads(cancel: Bool) async throws {
    let lab = Lab()
    let task = lab.start()
    defer { task.cancel() }
    try await lab.place()
    lab.original.header(2)
    try await lab.original.waitForRead(16)
    try await lab.resize()
    try await lab.replacement.draw(1, generation: 2)
    try await lab.expectPicture(lab.second)
    lab.replacement.header(2, generation: 2)
    try await lab.replacement.waitForRead(16)
    if cancel {
      task.cancel()
    } else {
      lab.control.reply(#""error":"locked""#, ok: false)
    }
    try await lab.expectBlank(lab.second)
    try await lab.expect(.retire(lab.second))
    try await lab.expect(.disconnected)
    let result = try await bounded { @MainActor in await task.result }
    if cancel {
      #expect(throws: CancellationError.self) { try result.get() }
    } else {
      #expect(throws: VirtualDeviceError.locked) { try result.get() }
    }
    #expect(lab.control.isCancelled && lab.original.isCancelled && lab.replacement.isCancelled)
    #expect(!lab.coordinator.acceptsInput(for: lab.second))
  }
}
