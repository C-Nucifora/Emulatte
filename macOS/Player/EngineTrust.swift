import AppLaunchers
import Darwin
import EngineClient
import Foundation
import PlayerCore
import Synchronization

/// Makes this process talk only to the engine that Emulatte started.
///
/// The app is that engine's parent and can tell by itself. A launcher asks
/// whether the engine's parent is the copy of Emulatte that made the launcher,
/// which wrote down how to recognise it. The session record says none of this,
/// because any program of this Mac user can edit it.
enum EngineTrust {
  /// The manager connects to an engine that somebody else started.
  static let isAttached = Mutex(false)

  /// Checking a program's signature reads all of it, so a process that passed is
  /// not asked again.
  private struct Verdict: Hashable {
    let process: Int32
    let started: UInt64
    let requirement: String
  }
  private static let passed = Mutex<Set<Verdict>>([])

  /// `launcher` is the launcher's `Info.plist`, or nil in the app itself.
  static func install(launcher: [String: Any]?) {
    let isLauncher = launcher != nil
    let manager =
      isLauncher
      ? launcher?[AppLauncher.managerKey] as? String
      : (try? AppLauncher.program).flatMap(AppLauncher.managerRequirement)
    // An ad hoc signature, as development builds have, only identifies one build.
    let isDevelopment = manager?.hasPrefix("cdhash ") == true
    let team: String?
    do {
      team = isLauncher ? nil : try SystemSignatures().appTeam()
    } catch {
      EnginePeer.require { _ in false }
      return
    }
    let rule = EnginePeerRule(
      ownID: getpid(), parent: EnginePeer.parent,
      isManager: { process in manager.map { runs(process, $0) } == true })
    EnginePeer.require { token in
      let isExternal =
        isDevelopment
        && (isLauncher
          ? SessionRecord.current().map { $0.refreshRate == nil } == true : isAttached.withLock { $0 })
      guard rule.accepts(token.process, isAttached: isExternal) else { return false }
      // The file was checked before the start. This is what really runs.
      guard let team else { return true }
      return runs(
        token.process,
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\"")
    }
  }

  /// Whether this process runs the program that runs here. A Developer ID build
  /// also accepts another version of itself.
  static func isSameProgram(_ token: audit_token_t) -> Bool {
    guard let requirement = (try? AppLauncher.program).flatMap(AppLauncher.managerRequirement)
    else { return false }
    return AppLauncher.isRunning(token, requirement: requirement)
  }

  /// For a launcher. Whether this process is the copy of Emulatte that made it.
  static func isManager(_ token: audit_token_t, launcher: [String: Any]?) -> Bool {
    guard let requirement = launcher?[AppLauncher.managerKey] as? String else { return false }
    return AppLauncher.isRunning(token, requirement: requirement)
  }

  private static func runs(_ process: Int32, _ requirement: String) -> Bool {
    guard let started = EnginePeer.startTime(of: process) else { return false }
    let verdict = Verdict(process: process, started: started, requirement: requirement)
    if passed.withLock({ $0.contains(verdict) }) { return true }
    guard AppLauncher.isRunning(process, requirement: requirement) else { return false }
    passed.withLock { _ = $0.insert(verdict) }
    return true
  }
}
