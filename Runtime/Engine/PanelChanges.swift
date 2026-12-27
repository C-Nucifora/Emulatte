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
  /// How long to wait for the turn in all, whatever moves. Fourteen windows ahead need
  /// 28 s at worst, with two waits of a second each, and twice that if each repairs its
  /// panel once. Nothing honest needs longer.
  public static let queue = Duration.seconds(60)
  static let interval = Duration.milliseconds(50)

  /// What came of asking for the turn. `holder` changes with every turn, so it shows
  /// whether the queue moves.
  public enum Entry: Sendable {
    case turn(any AnyObject & Sendable)
    case taken(holder: String)
    /// There is no lock to wait for.
    case unavailable
  }

  private let listed: @Sendable () async throws -> [Int: Size]
  private let send: @Sendable (EngineCommand) async throws -> Void
  private let enter: @Sendable () -> Entry
  private let stayAwake: @Sendable () -> (any AnyObject & Sendable)?
  private let onMove: @Sendable () -> Void
  private let clock: PanelClock

  /// `listed` is what Android has, and `send` returns once the engine has answered.
  /// `enter` takes the turn or says who has it. The turn ends with the value, also
  /// when its process ends. macOS must not slow this process down while it has what
  /// `stayAwake` returns, because others wait for it. `onMove` hears that the queue
  /// moves while something here waits in it.
  public init(
    clock: PanelClock = .awake,
    listed: @escaping @Sendable () async throws -> [Int: Size],
    send: @escaping @Sendable (EngineCommand) async throws -> Void,
    enter: @escaping @Sendable () -> Entry,
    stayAwake: @escaping @Sendable () -> (any AnyObject & Sendable)? = { nil },
    onMove: @escaping @Sendable () -> Void = {}
  ) {
    self.clock = clock
    self.listed = listed
    self.send = send
    self.enter = enter
    self.stayAwake = stayAwake
    self.onMove = onMove
  }

  /// False if Android doesn't list the panel in time. Then use `repair`.
  public func plug(_ port: Int, _ size: Size, rate: Int) async throws -> Bool {
    let awake = stayAwake()
    let turn = try await waitForTurn()
    defer { withExtendedLifetime((awake, turn)) {} }
    try await send(.display(port, width: size.width, height: size.height, refreshRate: rate))
    return try await settle { $0[port] != nil }
  }

  /// The sizes that `repair` uses to make news of a panel. The engine takes 64 to 8192.
  private static func others(than size: Size) -> [Size] {
    [2, 4].map { step in
      Size(width: size.width, height: size.height + (size.height > 8000 ? -step : step))
    }
  }
  /// Whether a repair came to its end only halfway.
  public static func isHalfRepaired(_ listed: Size, wanted: Size) -> Bool {
    others(than: wanted).contains(listed)
  }

  /// For a panel that is on in the engine but missing in Android, or there at another
  /// size. A new size makes the composer report it as connected once more.
  ///
  /// It ends with the right size in every case, or a panel that comes late would keep
  /// the other one. For a wrong size, count `attempt` from 0. The engine can have the
  /// right one already, and then only the second try is news.
  public func repair(
    _ port: Int, _ size: Size, rate: Int, attempt: Int
  ) async throws -> PanelRepairs.Outcome {
    // Before the turn, because windows ask this again and again. While Android is slow to
    // answer, each would keep the turn from the others for nothing.
    guard let early = try? await listed() else { return .unanswered }
    if early[port] == size { return .listed }
    let awake = stayAwake()
    let turn = try await waitForTurn()
    defer { withExtendedLifetime((awake, turn)) {} }
    func change(to next: Size) async throws -> Bool {
      try await send(.display(port, width: next.width, height: next.height, refreshRate: rate))
      return try await settle { $0[port] == next }
    }
    // It can have come while this waited.
    guard let panels = try? await listed() else { return .unanswered }
    let others = Self.others(than: size)
    switch panels[port] {
    case size?: return .listed
    case nil: _ = try await change(to: others[0])
    case let old?:
      // Never the size that Android lists. Its arrival would show nothing.
      if !attempt.isMultiple(of: 2), let news = others.first(where: { $0 != old }) {
        _ = try await change(to: news)
      }
    }
    return try await change(to: size) ? .listed : .notListed
  }

  /// Runs `answered` once the engine has let go of the panel, and returns when
  /// Android has too or the time is up.
  public func unplug(_ port: Int, answered: @Sendable () async -> Void = {}) async throws {
    let awake = stayAwake()
    let turn = try await waitForTurn()
    defer { withExtendedLifetime((awake, turn)) {} }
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
    let awake = stayAwake()
    let turn: (any AnyObject & Sendable)?
    do { turn = try await waitForTurn() } catch { return }
    defer { withExtendedLifetime((awake, turn)) {} }
    guard let old = try? await listed()[port] else { return }
    // No window has this size, so its arrival shows that Android heard of the "on".
    let mark = Size(width: old.width == 640 ? 642 : 640, height: 480)
    try? await send(.display(port, width: mark.width, height: mark.height))
    _ = try? await settle { $0[port] == mark }
    await Task { try? await send(.displayOff(port)) }.value
    _ = try? await settle(orSilent: true) { $0[port] == nil }
  }

  /// Nil if one holder took too long, if all of them did, or if there is no lock. Then
  /// go ahead without it. `repair` and `reclaim` are there for what that loses.
  private func waitForTurn() async throws -> (any AnyObject & Sendable)? {
    let start = clock.now()
    var moved = start
    var last: String?
    while true {
      try Task.checkCancellation()
      switch enter() {
      case .turn(let turn):
        onMove()
        return turn
      case .unavailable: return nil
      case .taken(let holder):
        // Any difference counts, also a name that is only half written.
        if holder != last {
          moved = clock.now()
          onMove()
        }
        last = holder
      }
      let now = clock.now()
      guard now < moved + Self.turn, now < start + Self.queue else { return nil }
      try await clock.pause(Self.interval)
    }
  }

  /// `orSilent` ends the wait if Android doesn't answer, as when it shuts down. Nothing
  /// can be lost any more then, and closing windows must not hold each other up.
  private func settle(
    orSilent: Bool = false, _ isDone: ([Int: Size]) -> Bool
  ) async throws -> Bool {
    let end = clock.now() + Self.settles
    while true {
      do {
        if isDone(try await listed()) { return true }
      } catch where orSilent { return false } catch {}
      try Task.checkCancellation()
      guard clock.now() < end else { return false }
      try await clock.pause(Self.interval)
    }
  }
}

extension EngineControl {
  /// Returns once the engine has answered or this connection has ended, and never
  /// before, because a command that was sent can't be called back.
  ///
  /// There is no limit. If the engine stalls during a change, this process keeps the
  /// turn and the lock of that panel. Others go ahead without the turn after
  /// `PanelChanges.turn`, and take other panels. It ends when the engine answers, or
  /// when it exits or is stopped, which closes the connection.
  public func finish(_ command: EngineCommand) async throws {
    try await withCheckedThrowingContinuation { continuation in
      post(command) { continuation.resume(with: $0) }
    }
  }
}
