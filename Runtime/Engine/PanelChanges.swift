/// Switches panels on and off without losing any of it in Android.
///
/// SurfaceFlinger tells the system server about each display through a socket that
/// holds about seven messages. While the system server is busy adding displays, that
/// one fills up. SurfaceFlinger then drops the event, and nothing asks again. See
/// `EventThread::dispatchEvent` and `DEFAULT_SOCKET_BUFFER_SIZE` in Android's
/// frameworks/native. So only one change is under way at a time on this Mac, and the
/// next waits until Android's own list shows it.
public struct PanelChanges: Sendable {
  public struct Size: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) {
      self.width = width
      self.height = height
    }
  }

  /// Longer waits don't help, because Android may have dropped the event. The lab
  /// lost nothing with a second between changes.
  public static let settles = Duration.seconds(1)
  /// How long to wait for the same holder. A queue can be long, but one that hangs
  /// must not stop all others. Losing an event, which can be repaired, is better then.
  public static let turn = Duration.seconds(5)
  static let interval = Duration.milliseconds(50)

  /// What came of asking for the turn. `holder` changes with every turn, so it shows
  /// whether the queue moves.
  public enum Entry: Sendable {
    case turn(any AnyObject & Sendable)
    case taken(holder: String)
  }

  private let listed: @Sendable () async throws -> [Int: Size]
  private let send: @Sendable (EngineCommand) async throws -> Void
  private let enter: @Sendable () -> Entry
  private let pause: @Sendable (Duration) async throws -> Void
  private let now: @Sendable () -> Duration

  /// `listed` is what Android has, and `send` returns once the engine has answered.
  /// `enter` takes the turn or says who has it. The turn ends with the value, also
  /// when its process ends.
  public init(
    listed: @escaping @Sendable () async throws -> [Int: Size],
    send: @escaping @Sendable (EngineCommand) async throws -> Void,
    enter: @escaping @Sendable () -> Entry
  ) {
    let start = SuspendingClock.now
    self.init(
      listed: listed, send: send, enter: enter, pause: { try await Task.sleep(for: $0) },
      now: { SuspendingClock.now - start })
  }

  init(
    listed: @escaping @Sendable () async throws -> [Int: Size],
    send: @escaping @Sendable (EngineCommand) async throws -> Void,
    enter: @escaping @Sendable () -> Entry,
    pause: @escaping @Sendable (Duration) async throws -> Void,
    now: @escaping @Sendable () -> Duration
  ) {
    self.listed = listed
    self.send = send
    self.enter = enter
    self.pause = pause
    self.now = now
  }

  /// False if Android doesn't list the panel in time. Then use `repair`.
  public func plug(_ port: Int, _ size: Size, rate: Int) async throws -> Bool {
    let turn = try await waitForTurn()
    defer { withExtendedLifetime(turn) {} }
    try await send(.display(port, width: size.width, height: size.height, refreshRate: rate))
    return try await settle { $0[port] != nil }
  }

  /// For a panel that is on in the engine but missing in Android. A new size makes
  /// the composer report it as connected once more. The right size follows as soon as
  /// Android has it. Count `attempt` from 0, because the same size again is no news.
  public func repair(_ port: Int, _ size: Size, rate: Int, attempt: Int) async throws -> Bool {
    let turn = try await waitForTurn()
    defer { withExtendedLifetime(turn) {} }
    // The engine takes 64 to 8192.
    let other = Size(width: size.width, height: size.height + (size.height > 8000 ? -2 : 2))
    let next = attempt.isMultiple(of: 2) ? other : size
    try await send(.display(port, width: next.width, height: next.height, refreshRate: rate))
    guard try await settle({ $0[port] != nil }) else { return false }
    if next != size {
      try await send(.display(port, width: size.width, height: size.height, refreshRate: rate))
      _ = try await settle { $0[port] == size }
    }
    return true
  }

  /// Runs `answered` once the engine has let go of the panel, and returns when
  /// Android has too or the time is up.
  public func unplug(_ port: Int, answered: @Sendable () async -> Void = {}) async throws {
    let turn = try await waitForTurn()
    defer { withExtendedLifetime(turn) {} }
    try? await send(.touch(display: port, contacts: []))
    try await send(.displayOff(port))
    await answered()
    _ = try await settle(orSilent: true) { $0[port] == nil }
  }

  /// For a panel that is off in the engine but still there in Android. The caller has
  /// its lock. Only a new "off" makes Android remove it, and the composer reports
  /// that only after an "on".
  ///
  /// The "on" alone would be worse than nothing. Android then keeps a display that
  /// never shows a picture, because SurfaceFlinger has a new one by now. So the "off"
  /// follows in every case, also if this is cancelled.
  public func reclaim(_ port: Int) async {
    let turn: (any AnyObject & Sendable)?
    do { turn = try await waitForTurn() } catch { return }
    defer { withExtendedLifetime(turn) {} }
    guard let old = try? await listed()[port] else { return }
    // No window has this size, so its arrival shows that Android heard of the "on".
    let mark = Size(width: old.width == 640 ? 642 : 640, height: 480)
    try? await send(.display(port, width: mark.width, height: mark.height))
    _ = try? await settle { $0[port] == mark }
    await Task { try? await send(.displayOff(port)) }.value
    _ = try? await settle(orSilent: true) { $0[port] == nil }
  }

  /// Nil if one holder took too long. Then go ahead without it.
  private func waitForTurn() async throws -> (any AnyObject & Sendable)? {
    var end = now() + Self.turn
    var last: String?
    while true {
      try Task.checkCancellation()
      switch enter() {
      case .turn(let turn): return turn
      case .taken(let holder):
        if holder != last { end = now() + Self.turn }
        last = holder
      }
      guard now() < end else { return nil }
      try await pause(Self.interval)
    }
  }

  /// `orSilent` ends the wait if Android doesn't answer, as when it shuts down. Nothing
  /// can be lost any more then, and closing windows must not hold each other up.
  private func settle(
    orSilent: Bool = false, _ isDone: ([Int: Size]) -> Bool
  ) async throws -> Bool {
    let end = now() + Self.settles
    while true {
      do {
        if isDone(try await listed()) { return true }
      } catch where orSilent { return false } catch {}
      try Task.checkCancellation()
      guard now() < end else { return false }
      try await pause(Self.interval)
    }
  }
}

extension EngineControl {
  /// Returns once the engine has answered or this connection has ended, and never
  /// before, because a command that was sent can't be called back.
  public func finish(_ command: EngineCommand) async throws {
    try await withCheckedThrowingContinuation { continuation in
      post(command) { continuation.resume(with: $0) }
    }
  }
}
