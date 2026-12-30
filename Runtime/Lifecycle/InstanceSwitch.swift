import Foundation

/// Decides which launcher requests reach which Android, and carries one
/// accepted switch from the person's answer to the end.
///
/// One Android runs at a time. A launcher asks again and again, may ask twice
/// and may go away, so nothing here depends on it once a switch has begun. The
/// caller does the work and reports each step with the switch's ID. A late
/// report about another switch changes nothing.
public struct InstanceSwitch<Owner: Hashable & Sendable>: Sendable {
  /// One start of one Android. Its ID is new each time, so consent to stop it
  /// can't reach a later start.
  public struct Boot: Equatable, Sendable {
    public let owner: Owner
    public let id: UUID

    public init(owner: Owner, id: UUID) {
      self.owner = owner
      self.id = id
    }
  }

  public enum Stage: Equatable, Sendable {
    /// The other Android still runs while the caller checks the target.
    case checking
    case stopping
    case starting
  }

  public struct Active: Equatable, Sendable {
    public let id: UUID
    public let target: Owner
    /// Nil if nothing ran.
    public let replaces: Boot?
    public fileprivate(set) var stage = Stage.checking
  }

  public enum Answer: Equatable, Sendable {
    /// Its own Android runs, or starts now.
    case open
    /// Check the target, then call `checked`.
    case begin(UUID)
    /// A switch to its Android is under way.
    case wait
    /// Another Android runs. Only an answer about this boot counts.
    case ask(Boot)
    /// A switch to this other Android is under way.
    case refuse(Owner)
  }

  public enum Step: Equatable, Sendable {
    case stop, start
    /// Something else runs by now, or the switch is over. Drop what was checked.
    case abandon
  }

  public private(set) var active: Active?

  public init() {}

  /// `agreed` is the boot that the person agreed to stop.
  public mutating func receive(_ target: Owner, agreed: UUID?, running: Boot?) -> Answer {
    if let active {
      guard active.target == target else { return .refuse(active.target) }
      return active.stage == .starting && running?.owner == target ? .open : .wait
    }
    if let running {
      if running.owner == target { return .open }
      guard agreed == running.id else { return .ask(running) }
    }
    let next = Active(id: UUID(), target: target, replaces: running)
    active = next
    return .begin(next.id)
  }

  /// The target can start, and the person has answered every question.
  public mutating func checked(_ id: UUID, running: Boot?) -> Step {
    guard let active, active.id == id, active.stage == .checking else { return .abandon }
    guard let running else {
      self.active?.stage = .starting
      return .start
    }
    guard running == active.replaces else {
      self.active = nil
      return .abandon
    }
    self.active?.stage = .stopping
    return .stop
  }

  public enum Ending: Equatable, Sendable {
    /// No switch is under way, or its checks still are. They go on.
    case nothing
    case drop
    /// The target stopped before it was ready. `stopped` is what it replaced.
    case failed(target: Owner, stopped: Owner?)
    case start
  }

  /// An engine has gone, whoever ended it. A quit never starts the target.
  public mutating func engineEnded(isQuitting: Bool) -> Ending {
    guard let active else { return .nothing }
    if isQuitting { return .drop }
    if active.stage == .starting {
      return .failed(target: active.target, stopped: active.replaces?.owner)
    }
    return stopped() ? .start : .nothing
  }

  /// Nothing runs any more. Returns whether to start the target now.
  public mutating func stopped() -> Bool {
    guard active?.stage == .stopping else { return false }
    active?.stage = .starting
    return true
  }

  /// An Android is ready. Only the target's own start completes the switch. The
  /// one to be replaced may still have been starting when the person agreed.
  public mutating func connected(_ owner: Owner) -> Bool {
    guard let active, active.stage == .starting, active.target == owner else { return false }
    self.active = nil
    return true
  }

  /// The switch failed or was called off.
  public mutating func end() -> Active? {
    defer { active = nil }
    return active
  }
}

/// Several launchers can ask for Android System before its window can open.
public struct SystemRequest<Owner: Hashable & Sendable>: Sendable {
  private var pending: [Int32: (owner: Owner, isRunning: @Sendable () -> Bool)] = [:]

  public init() {}

  public mutating func ask(_ pid: Int32, owner: Owner) { ask(pid, owner: owner) { true } }

  package mutating func ask(_ pid: Int32, owner: Owner, isRunning: @escaping @Sendable () -> Bool) {
    pending[pid] = (owner, isRunning)
  }

  public mutating func take(for owner: Owner) -> Int32? {
    take(for: owner, switchingTo: nil)
  }

  /// Open once for any live requester. The old Android can connect while
  /// the manager is still checking the one it will switch to.
  package mutating func take(
    for owner: Owner, switchingTo target: Owner?, accepts: (Int32) -> Bool = { _ in true }
  ) -> Int32? {
    defer { keepOnly(target == owner ? nil : target) }
    return pending.first { pid, request in
      request.owner == owner && request.isRunning() && accepts(pid)
    }?.key
  }

  package mutating func keepOnly(_ owner: Owner?) {
    pending = pending.filter { $0.value.owner == owner }
  }

  public mutating func forget(_ pid: Int32) { pending[pid] = nil }
  public mutating func forget() { pending = [:] }
}
