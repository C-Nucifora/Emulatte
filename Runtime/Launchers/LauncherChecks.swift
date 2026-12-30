import Foundation

/// A launcher that quit during its check must stay closed.
public struct LauncherRetry: Sendable {
  private let session: UUID?

  public init?(session: UUID?, isRunning: Bool) {
    guard isRunning else { return nil }
    self.session = session
  }

  /// A Dock open can start Android. A library open still belongs to its original
  /// session, even if Android stops after we hand the retry to Launch Services.
  public func arguments(current: UUID?) -> [String]? {
    guard let session else { return [] }
    guard session == current else { return nil }
    return ["--session", session.uuidString]
  }
}

/// Remembers the tamper check of each process that says it is a launcher.
///
/// A check reads whole files, so it runs elsewhere and once for each process.
/// What the process asks for meanwhile waits here. A launcher repeats its
/// request until someone answers, so equal requests are kept once.
public struct LauncherChecks<Process: Equatable, Request: Equatable> {
  private enum State {
    case checking([Request])
    case accepted(LauncherComponent)
    case refused
  }

  public enum Step: Equatable {
    /// Start a check, then call `finish`.
    case check
    /// A check is running, or this process has already been refused.
    case ignore
    case handle
  }

  private var entries: [pid_t: (process: Process, state: State)] = [:]

  public init() {}

  public mutating func receive(_ request: Request, from process: Process, pid: pid_t) -> Step {
    // macOS can reuse a number before it reports that the old process ended.
    guard let entry = entries[pid], entry.process == process else {
      entries[pid] = (process, .checking([request]))
      return .check
    }
    switch entry.state {
    case .accepted: return .handle
    case .refused: return .ignore
    case .checking(let waiting):
      if !waiting.contains(request) {
        entries[pid] = (process, .checking(waiting + [request]))
      }
      return .ignore
    }
  }

  /// Returns the requests that waited, or nil if the process has ended since.
  public mutating func finish(
    _ process: Process, pid: pid_t, accepted component: LauncherComponent?
  ) -> [Request]? {
    guard let entry = entries[pid], entry.process == process,
      case .checking(let waiting) = entry.state
    else { return nil }
    entries[pid] = (process, component.map(State.accepted) ?? .refused)
    return waiting
  }

  /// A running launcher keeps its checked component even if its bundle moves.
  public func component(of process: Process, pid: pid_t) -> LauncherComponent? {
    guard let entry = entries[pid], entry.process == process,
      case .accepted(let component) = entry.state
    else { return nil }
    return component
  }

  public func refused(_ process: Process, pid: pid_t) -> Bool {
    guard let entry = entries[pid], entry.process == process, case .refused = entry.state
    else { return false }
    return true
  }

  public mutating func forget(_ process: Process, pid: pid_t) {
    if entries[pid]?.process == process { entries[pid] = nil }
  }
}
