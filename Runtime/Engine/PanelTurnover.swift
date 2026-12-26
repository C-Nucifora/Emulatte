/// How a new window takes a panel while others close.
public enum PanelTurnover {
  /// Its lock is free as soon as the engine has let go, but Android can list the
  /// panel for a moment longer. The 5 s is a guess, and the same as in `UnheldPanels`.
  public static let patience = Duration.seconds(5)
  static let interval = Duration.milliseconds(150)

  /// Returns nil if every panel has a window, or if none became free in time.
  ///
  /// `lease` takes a free panel that isn't in `ports`, or returns nil. `hasWindow`
  /// must not go by the lock alone. The manager holds it for a moment to switch off
  /// a panel that no window has, and that is the one to wait for.
  public static func take<Lease>(
    patience: Duration = patience, isolation: isolated (any Actor)? = #isolation,
    pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    ports: () async throws -> Set<Int>, lease: (Set<Int>) throws -> Lease?,
    hasWindow: (Int) -> Bool
  ) async throws -> Lease? {
    let deadline = SuspendingClock.now + patience
    while true {
      let occupied = try await ports()
      try Task.checkCancellation()
      if let lease = try lease(occupied) { return lease }
      guard .now < deadline, !(1...15).allSatisfy(hasWindow) else { return nil }
      try await pause(interval)
    }
  }
}

/// The name that a launcher writes into the lock of its panel.
public struct PanelOwner: Equatable, Sendable {
  public let session: String
  public let process: Int32

  public init(session: String, process: Int32) {
    self.session = session
    self.process = process
  }

  /// Nil for an empty lock, or one that holds anything else.
  public init?(_ text: String) {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, let process = Int32(parts[1]), process > 0 else {
      return nil
    }
    self.init(session: String(parts[0]), process: process)
  }

  public var text: String { "\(session):\(process)" }
}
