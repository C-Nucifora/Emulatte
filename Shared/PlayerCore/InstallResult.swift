import Foundation

/// Keep the receipt with the open package. A launcher can belong to an older install,
/// and some packages never have a launcher, so a list cannot confirm this attempt.
public enum InstallResult: Sendable {
  case ready
  case installed
  case incomplete(GameDataFailure)
  case locked
  case declined
  case incompatible
  case outOfStorage
  case invalidPackage
  case unreadablePackage
  case conflict
  case blocked
  case timedOut
  case rejected
  case cancelled
  case unconfirmed
  case interrupted
  case gameDataInterrupted

  /// Installer.java appends Android's private detail after a colon. Older
  /// guests also report cancellation this way, without the aborted code.
  package static func rejection(_ reason: String) -> Self {
    switch reason.prefix(while: { $0 != ":" }) {
    case "install aborted": .declined
    case "install incompatible": .incompatible
    case "install out of storage": .outOfStorage
    case "install invalid": .invalidPackage
    case "install conflict": .conflict
    case "install blocked": .blocked
    case "install timed out": .timedOut
    default: .rejected
    }
  }

  public var complete: Bool {
    if case .installed = self { return true }
    return false
  }

  public var gameDataFailure: GameDataFailure? {
    if case .incomplete(let failure) = self { return failure }
    return nil
  }

  public var needsCheck: Bool {
    switch self {
    case .cancelled, .unconfirmed, .interrupted, .gameDataInterrupted: true
    case .incomplete(let failure): failure.reason == .appChanged
    default: false
    }
  }

  public var message: String? {
    switch self {
    case .ready, .installed: nil
    case .locked:
      "Unlock Android in the Android System window, then try installing again. The transfer will start over."
    case .declined:
      "Installation was cancelled in Android."
    case .incompatible:
      "Android says this app is incompatible with this device. Check the publisher’s requirements."
    case .outOfStorage:
      "Android couldn’t store this app. Free up space in Android and try again."
    case .invalidPackage:
      "Android rejected this package as invalid. Get a fresh copy from the publisher."
    case .unreadablePackage:
      "An APK changed or couldn’t be read. Choose the package and any matching splits again."
    case .conflict:
      "Android found a conflict with an installed app. Check the installed version and where the update came from."
    case .blocked:
      "Android blocked the installation. Check for a message in Android System."
    case .timedOut:
      "The installation timed out in Android. Check the installed version before trying again."
    case .rejected:
      "Android declined the installation. Check the app’s requirements and the files you selected."
    case .cancelled:
      "Emulatte stopped waiting. Android may still finish an installation you confirmed."
    case .unconfirmed:
      "Emulatte couldn't confirm whether Android installed the app."
    case .interrupted:
      "Android disconnected before Emulatte could confirm the installation."
    case .gameDataInterrupted:
      "Android installed the app. Some game data may be missing. Installing again restarts the copy."
    case .incomplete(let failure): failure.errorDescription
    }
  }

  /// Never carry copied file names into another Android session.
  public func disconnected(installing: Bool, copyingGameData: Bool) -> Self {
    if installing { return copyingGameData ? .gameDataInterrupted : .interrupted }
    switch self {
    case .installed: return .ready
    case .incomplete(let failure): return failure.reason == .appChanged ? self : .gameDataInterrupted
    default: return self
    }
  }
}

/// Android confirmed the APKs. A lost reply can leave the last file unconfirmed.
public struct GameDataFailure: LocalizedError, Sendable {
  public enum Reason: Error, Equatable, Sendable {
    case unsupported
    case needsPermission
    case needsRestart
    case appChanged
    case cancelled
    case insufficientSpace(free: UInt64, needed: UInt64)
    case failed
  }

  public let reason: Reason
  public let confirmed: Int
  public let total: Int
  public let file: String?
  /// Only files copied from this archive can be skipped on a retry.
  let copied: Set<String>
  /// Android's lastUpdateTime when this attempt listed the expansion files.
  var updated: Int64? = nil

  public var errorDescription: String? {
    let detail: String
    switch reason {
    case .appChanged:
      return "The app changed before the game data finished copying. Check the installed version and open the matching XAPK."
    case .unsupported:
      detail = "This Android image cannot copy game data. Update the image."
    case .needsPermission:
      detail = """
        In Emulatte Guest Service settings, open Install unknown apps and allow this source. \
        Then restart Android.
        """
    case .needsRestart:
      detail = "Restart Android so it can copy game data."
    case .cancelled:
      detail = "The game data transfer stopped."
    case .insufficientSpace(let free, let needed):
      let sizes = [free, needed].map {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file)
      }
      detail = "Android has \(sizes[0]) free for \(sizes[1]) of game data. Free up space in Android."
    case .failed:
      detail = "Check for prompts in Android System and free up space if needed."
    }
    let state: String
    if file != nil {
      state = "Android confirmed \(confirmed) of \(total) game data files."
    } else if copied.isEmpty {
      state = "No game data was copied."
    } else {
      state = "No more game data was copied."
    }
    return """
      The app is installed. \(state) \(detail) \
      Choosing Install Again reinstalls the app and retries the copy.
      """
  }
}

/// One attempt can involve both an install-source question and an app confirmation.
package struct InstallWait: Sendable {
  package let id = UUID()
  private var prompt: String?
  private var deferred = false
  package enum Window: Sendable { case visible, closed, minimized, covered }
  package var window: Window = .visible

  package var message: String? {
    guard let prompt else { return nil }
    switch window {
    case .visible: return prompt
    case .closed: return "Reopen Android System to finish the installation, or choose Cancel."
    case .minimized: return "Restore Android System to finish the installation, or choose Cancel."
    case .covered: return "Bring Android System to the front to finish the installation, or choose Cancel."
    }
  }

  package init() {}

  package func acceptsProgress(
    _ bytes: UInt64, after previous: UInt64?, from attempt: UUID, task: Task<Void, Never>?
  ) -> Bool {
    id == attempt && task?.isCancelled == false && bytes >= (previous ?? 0)
  }

  package enum Action { case raise, notify, none }

  package mutating func begin(confirmedPrompt: Bool, active: Bool) -> Action {
    guard prompt == nil else { return .none }
    prompt = confirmedPrompt
      ? """
        Confirm or cancel the installation in Android System. \
        Android may first ask if Emulatte Guest Service can install apps.
        """
      : "Check the Android System window for an installation prompt."
    deferred = !active
    return active ? .raise : .notify
  }

  package mutating func becameActive() -> Action {
    guard deferred else { return .none }
    deferred = false
    return .raise
  }
}
