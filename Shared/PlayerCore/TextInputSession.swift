import CoreGraphics
import Foundation
import Synchronization

/// Hears about the Android editor on one display. `InputView` in PlayerInput has these methods.
@MainActor
public protocol TextInputSessionDelegate: AnyObject {
  /// An editor on the display took Android's input. `restarted` means the same editor started
  /// over because the app changed its text. `action` is set only for an editor that names its
  /// own Return action.
  func textInputEditorChanged(
    display: Int, package: String, inputType: Int, imeOptions: Int, action: Int?, isPassword: Bool,
    restarted: Bool)
  /// No editor on the display has input, or the guest is not connected.
  func textInputEditorLost()
  /// Without an editor, whether raw keys go into a password, such as the one of the lock screen.
  func textInputTakesRawPassword(_ takes: Bool)
  /// `caret` is in pixels of the unrotated display, with y running down. It is nil if the
  /// editor cannot say where its caret is.
  func textInputCaretMoved(to caret: CGRect?, displaySize: CGSize)
  /// Android has dealt with every operation up to `sequence`.
  func textInputApplied(through sequence: UInt64)
  /// Something else moved the Android caret. What operations up to `sequence` typed may no
  /// longer sit before it. `composing` says whether the editor still has composing text.
  func textInputDisplaced(through sequence: UInt64, composing: Bool)
}

/// Types into Android through the guest's input method, for the display on one port.
///
/// It keeps one `text.attach` connection open and connects again if the guest goes away. Each
/// operation returns its number, which only ever grows, or 0 if the guest is not connected and
/// nothing was sent. Counts and offsets are UTF-16 units.
///
/// The session never receives an editor's text. See the guest service's README for what the
/// guest does send.
@MainActor
public final class TextInputSession {
  public weak var delegate: (any TextInputSessionDelegate)?

  /// A guest that leaves an operation unanswered this long, and does not say that it waits for
  /// the app, is taken to be stuck.
  var patience = Duration.seconds(5)
  var retryDelay = Duration.seconds(2)
  // Tests advance the watchdog after the guest has read or answered a frame.
  var waitForWatchdog: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

  private let guest: GuestClient
  private let port: Int
  private let hasOwnConnection: Bool
  /// Android has refused the last request, and the next one waits for its time.
  private var isRefused = false
  private var task: Task<Void, Never>?
  private var connection: TextInputConnection?
  private var watchdog: Task<Void, Never>?
  private var sequence: UInt64 = 0
  private var applied: UInt64 = 0
  /// How often the guest has said that it waits for the app.
  private var busyReports = 0
  /// Raw keys the next operation names. See `keysSent`.
  private var keys: [Int] = []
  private var skippedKeys = 0

  /// `port` is the display's physical port, which is the engine's display index.
  ///
  /// With `hasOwnConnection`, the guest can answer this window alone. It then calls every
  /// operation unknown until Android lists the display, so that says nothing about the
  /// age of the guest, and this asks again.
  public init(guest: GuestClient, port: Int, hasOwnConnection: Bool = false) {
    self.guest = guest
    self.port = port
    self.hasOwnConnection = hasOwnConnection
  }

  deinit {
    task?.cancel()
    watchdog?.cancel()
  }

  /// Connects, and keeps connecting until `stop`. Android may still be starting. Call it
  /// again when the display is there, so that nobody waits for the next try after a refusal.
  public func start() {
    if isRefused {
      task?.cancel()
      task = nil
      isRefused = false
    }
    guard task == nil else { return }
    task = Task { [weak self, guest, port] in
      while !Task.isCancelled {
        do {
          let connection = try await TextInputConnection.open(guest, port: port)
          // Hold the session only while handling an event, so that dropping it ends this.
          if Task.isCancelled || self == nil { return connection.close() }
          self?.connection = connection
          while true {
            let event = try await connection.next()
            guard !Task.isCancelled, let self else { return connection.close() }
            self.receive(event)
          }
        } catch {
          // The watchdog cancels only the socket. If stop() cancelled this task,
          // a new session may already be using the same delegate.
          guard !Task.isCancelled else { return }
          let isNotYet =
            self?.hasOwnConnection == true && (error as? GuestError)?.isUnknownOperation == true
          self?.isRefused = isNotYet
          self?.disconnected()
          // An older guest service does not know the operation. Asking again cannot help.
          if case GuestError.rejected = error, !isNotYet { return }
        }
        guard let delay = self?.retryDelay else { return }
        do { try await Task.sleep(for: delay) } catch { return }
        self?.isRefused = false
      }
    }
  }

  public func stop() {
    task?.cancel()
    task = nil
    isRefused = false
    disconnected()
  }

  /// Replaces the composing text if there is some, and otherwise `units` before the caret
  /// that this session typed. Leaves the caret after the new text.
  @discardableResult
  public func commit(_ text: String, replacing units: Int) -> UInt64 {
    send(.commit(text: text, replacing: units))
  }

  /// As `commit`, but the text stays open for more changes. `selection` lies within it.
  @discardableResult
  public func compose(_ text: String, selection: Range<Int>, replacing units: Int) -> UInt64 {
    send(.compose(text: text, selection: selection, replacing: units))
  }

  /// Makes the composing text ordinary text. The next commit can restore
  /// the remainder of a word that was reopened in the middle.
  @discardableResult
  public func finishComposing(restoringSuffix: Bool = false) -> UInt64 {
    send(.finish(suffix: restoringSuffix))
  }

  /// Asks the guest to answer once input has settled after a key, a click or an editor action.
  /// The delegate hears of a new editor before it hears that this was applied. There must be no
  /// composing text, because this would finish it.
  @discardableResult
  public func settle() -> UInt64 {
    send(.settle)
  }

  /// Deletes text before the caret that this session typed.
  @discardableResult
  public func delete(before units: Int) -> UInt64 {
    send(.delete(before: units))
  }

  /// Performs an editor action, such as `EditorInfo.IME_ACTION_SEARCH`.
  @discardableResult
  public func performEditorAction(_ action: Int) -> UInt64 {
    send(.action(id: action))
  }

  /// Presses and releases an Android key, given as a `KeyEvent` key code and meta state.
  @discardableResult
  public func sendKey(_ keyCode: Int, metaState: Int) -> UInt64 {
    send(.key(code: keyCode, meta: metaState))
  }

  /// Names the raw keys that went to the engine's keyboard since the last operation, oldest
  /// first, as the engine's key codes, negative for a release. `skipped` counts older ones
  /// that are left out. The next operation carries them. The guest then types only after it
  /// has seen those keys pass, so text cannot overtake a key pressed before it.
  public func keysSent(_ keys: [Int], skipped: Int) {
    self.keys = keys
    skippedKeys = skipped
  }

  private func send(_ operation: TextInputOperation) -> UInt64 {
    defer {
      keys = []
      skippedKeys = 0
    }
    guard let connection,
      let body = try? operation.frame(sequence: sequence + 1, keys: keys, skipped: skippedKeys)
    else { return 0 }
    sequence += 1
    connection.send(body)
    watch()
    return sequence
  }

  private func receive(_ event: TextInputEvent?) {
    switch event {
    case .editor(let editor, let restarted):
      delegate?.textInputEditorChanged(
        display: editor.display, package: editor.package, inputType: editor.inputType,
        imeOptions: editor.imeOptions, action: editor.action, isPassword: editor.isPassword,
        restarted: restarted)
    case .idle(let password):
      delegate?.textInputEditorLost()
      delegate?.textInputTakesRawPassword(password)
    case .caret(let caret):
      delegate?.textInputCaretMoved(to: caret?.rect, displaySize: caret?.displaySize ?? .zero)
    case .applied(let sequence):
      applied = max(applied, sequence)
      delegate?.textInputApplied(through: sequence)
    case .moved(let sequence, let composing):
      delegate?.textInputDisplaced(through: sequence, composing: composing)
    case .busy:
      busyReports += 1
    case .ready, nil:
      break
    }
  }

  private func disconnected() {
    watchdog?.cancel()
    watchdog = nil
    connection?.close()
    connection = nil
    // Nothing more will be heard about what was sent on that connection.
    applied = sequence
    delegate?.textInputEditorLost()
    delegate?.textInputTakesRawPassword(false)
  }

  /// Closes a connection whose guest has stopped answering, so that typing falls back to raw
  /// keys and the session connects again.
  private func watch() {
    guard watchdog == nil else { return }
    watchdog = Task { [weak self, waitForWatchdog] in
      while !Task.isCancelled {
        guard let newest = self?.sequence, let patience = self?.patience,
          let reports = self?.busyReports
        else { return }
        do { try await waitForWatchdog(patience) } catch { return }
        guard let self, !Task.isCancelled else { return }
        if self.applied >= self.sequence {
          self.watchdog = nil
          return
        }
        if self.applied < newest, self.busyReports == reports {
          self.watchdog = nil
          self.connection?.close()
          return
        }
      }
    }
  }
}

/// One `text.attach` connection. Reads block a private queue. Writes go out in order on
/// another, so sending never holds up the main thread.
final class TextInputConnection: Sendable {
  /// Queued frames beyond this mean the guest has stopped reading.
  /// 1,024 is far beyond typing. The number is a guess.
  private static let maxQueued = 1_024

  private let socket: GuestSocket
  private let reads = DispatchQueue(label: "PlayerCore.TextInput.read", qos: .userInteractive)
  private let writes = DispatchQueue(label: "PlayerCore.TextInput.write", qos: .userInteractive)
  private let queued = Atomic(0)

  private init(socket: GuestSocket) {
    self.socket = socket
  }

  /// Connects and attaches to the display on `port`. Returns once the guest says it is ready.
  static func open(_ guest: GuestClient, port: Int) async throws -> TextInputConnection {
    let connection = TextInputConnection(socket: GuestSocket())
    let request = try JSONEncoder().encode(Attach(port: port))
    let first = try await connection.io { [route = guest.route] socket in
      try socket.connect(route)
      try socket.write(Self.framed(request))
      return try Self.receive(from: socket)
    }
    guard first == .ready else { throw GuestError.invalidReply }
    return connection
  }

  /// Queues the body of one operation.
  func send(_ body: Data) {
    guard queued.add(1, ordering: .relaxed).newValue <= Self.maxQueued else {
      return socket.cancel()
    }
    writes.async { [self] in
      defer { queued.subtract(1, ordering: .relaxed) }
      // A failed write also ends the read, which is where the session notices.
      do { try socket.write(Self.framed(body)) } catch { socket.cancel() }
    }
  }

  /// The next event. Nil stands for one that this version does not know.
  // Tests can cancel once the read queue has entered the operation.
  func next(onRead: @escaping @Sendable () -> Void = {}) async throws -> TextInputEvent? {
    try await io { socket in
      onRead()
      return try Self.receive(from: socket)
    }
  }

  func close() {
    socket.cancel()
  }

  private struct Attach: Encodable {
    let v = 1
    let op = "text.attach"
    let port: Int
  }

  private static func framed(_ body: Data) -> Data {
    var size = UInt32(body.count).bigEndian
    return withUnsafeBytes(of: &size) { Data($0) } + body
  }

  private static func receive(from socket: GuestSocket) throws -> TextInputEvent? {
    let count = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...1 << 20).contains(count) else { throw GuestError.invalidReply }
    return try TextInputEvent.read(try socket.read(count))
  }

  /// Keeps blocking socket work off the cooperative pool. Cancellation can make a blocked
  /// read fail with a transport error, so it is checked before the result is unwrapped.
  private func io<T: Sendable>(_ work: @escaping @Sendable (GuestSocket) throws -> T)
    async throws -> T
  {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result = await withCheckedContinuation { continuation in
        reads.async { [socket] in continuation.resume(returning: Result { try work(socket) }) }
      }
      try Task.checkCancellation()
      return try result.get()
    } onCancel: {
      socket.cancel()
    }
  }
}
