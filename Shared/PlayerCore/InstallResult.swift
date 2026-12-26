import Foundation

/// Keep the receipt with the open package. A launcher can belong to an older install,
/// and some packages never have a launcher, so a list cannot confirm this attempt.
public enum InstallResult: Sendable {
  case ready
  case installed
  case incomplete(GameDataFailure)
  case locked
  case declined
  case rejected
  case cancelled
  case unconfirmed
  case interrupted
  case gameDataInterrupted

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
    case .rejected:
      "Android declined the installation. Check the app's requirements and your free space in Android."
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
    case .incomplete: return .gameDataInterrupted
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

  public var errorDescription: String? {
    let detail: String
    switch reason {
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
  private var closed = false

  package var message: String? {
    closed ? "Reopen Android System to finish the installation, or choose Cancel." : prompt
  }

  package init() {}

  package mutating func begin(confirmedPrompt: Bool) -> Bool {
    guard prompt == nil else { return false }
    prompt = confirmedPrompt
      ? "Android is asking you to confirm the installation in the Android System window."
      : "Check the Android System window for an installation prompt."
    return true
  }

  package mutating func windowVisible(_ visible: Bool) {
    closed = prompt != nil && !visible
  }
}
