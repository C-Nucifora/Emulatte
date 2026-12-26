/// Switches off panels that Android still has although no window holds them.
///
/// The engine's answer to `display <n> off` says only that the engine has let go. If
/// Android doesn't follow, the closing window can't know, and neither can the
/// manager, because the window has already taken its name off the lock. New windows
/// avoid every panel that Android lists, so such a one would be lost until Android
/// restarts.
///
/// A window holds the lock of its panel before it switches it on, and until the
/// engine has switched it off. So whoever has the lock can switch the panel off
/// without hitting a window.
public actor UnheldPanels {
  /// Android normally follows in a tenth of a second.
  public static let interval = Duration.milliseconds(500)
  /// How often to look before a panel counts as lost. That is 5 seconds.
  public static let looks = 10

  private let listed: @Sendable () async throws -> Set<Int>
  private let claim: @Sendable (Int) -> (any AnyObject & Sendable)?
  private let unplug: @Sendable (Int) async -> Void
  private let pause: @Sendable (Duration) async throws -> Void
  private let onLost: @Sendable (Set<Int>) -> Void

  private var task: Task<Void, Never>?
  private var isDue = false
  private var isOver = false
  private var lost: Set<Int> = []

  /// `claim` takes the lock of a panel, or returns nil if somebody has it. The lock
  /// ends with the value. `unplug` returns once the engine has answered or gone.
  /// `onLost` hears each change of the panels that stay on, and so also that there
  /// are none any more.
  public init(
    listed: @escaping @Sendable () async throws -> Set<Int>,
    claim: @escaping @Sendable (Int) -> (any AnyObject & Sendable)?,
    unplug: @escaping @Sendable (Int) async -> Void,
    pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    onLost: @escaping @Sendable (Set<Int>) -> Void
  ) {
    self.listed = listed
    self.claim = claim
    self.unplug = unplug
    self.pause = pause
    self.onLost = onLost
  }

  /// Ask when a window has gone and when a new one comes. Returns at once.
  public func look() {
    isDue = true
    guard task == nil, !isOver else { return }
    task = Task {
      while isDue, !isOver {
        isDue = false
        await settle()
      }
      task = nil
    }
  }

  /// This Android has ended, and its panels with it.
  public func stop() {
    isOver = true
    task?.cancel()
  }

  private func settle() async {
    // One that has only just closed needs no second command.
    var before: Set<Int> = []
    for look in 1...Self.looks {
      if let ports = try? await listed() {
        var unheld: Set<Int> = []
        for port in ports.intersection(1...15).sorted() where !isOver {
          guard let lock = claim(port) else { continue }
          unheld.insert(port)
          if before.contains(port) || lost.contains(port) { await unplug(port) }
          withExtendedLifetime(lock) {}
        }
        guard !isOver else { return }
        // Good news doesn't have to wait.
        report(look == Self.looks ? unheld : lost.intersection(unheld))
        if unheld.isEmpty { return }
        before = unheld
      }
      guard look < Self.looks else { return }
      do { try await pause(Self.interval) } catch { return }
    }
  }

  private func report(_ now: Set<Int>) {
    guard now != lost else { return }
    lost = now
    onLost(now)
  }

  /// What the library says, or nil if all panels are fine.
  public static func warning(for lost: Set<Int>) -> String? {
    guard !lost.isEmpty else { return nil }
    let room = 15 - lost.count
    let windows = room == 1 ? "1 app window" : "\(room) app windows"
    return
      "Android kept a display on after its window closed. Until you restart Android, you can open \(room == 0 ? "no app windows" : "at most \(windows)")."
  }
}

extension EngineControl {
  /// Releases every touch and unplugs a panel. Returns once the engine has answered
  /// or this connection has ended, and never before, because a command that was sent
  /// can't be called back.
  public func unplugAndWait(_ display: Int) async {
    post(.touch(display: display, contacts: []))
    await withCheckedContinuation { continuation in
      post(.displayOff(display)) { _ in continuation.resume() }
    }
  }
}
