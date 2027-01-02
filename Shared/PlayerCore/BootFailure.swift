import EngineClient
import Foundation

public enum BootFailure {
  #if canImport(Darwin)
    /// An app update can remove the activity a window was opened with. Only a
    /// refusal of the launch itself calls for a refresh of the app list.
    package static func reopenAdvice(_ error: any Error) -> String? {
      let retry =
        "Choose File > Reopen App to try again. If the app was updated, go to Applications in the Emulatte library, click Refresh and open the app from the list."
      switch error {
      case EngineError.connectionRefused(result: LinkRefusal.failed.rawValue): return retry
      case GuestError.rejected: return "\(error.localizedDescription)\n\n\(retry)"
      default: return nil
      }
    }
  #endif

  /// A failed connection can also surface as a waiting update's notice.
  /// Keep command text, paths and protocol replies in development builds.
  package static func connection(
    _ error: any Error, labels: RuntimeLabels, stopping: Bool = false
  ) -> String {
    guard !labels.development else { return error.localizedDescription }
    // The shutdown alert already offers to wait or force a stop. A restart
    // isn't possible while that decision is pending.
    let communication = "Emulatte couldn’t communicate with Android."
    if stopping, let failure = error as? EngineError {
      if failure == .untrustedPeer {
        return "Another program answered in place of Android. Emulatte sent it nothing."
      }
      return communication
    }
    #if canImport(Darwin)
      if let failure = error as? GuestError {
        switch (failure, stopping) {
        case (.invalidReply, true), (.transport, true), (.unavailable, true): return communication
        case (.unavailable, false):
          return "Android isn’t ready. Wait a moment and try again."
        case (.invalidReply, false):
          return "Android sent a reply Emulatte couldn’t read. Update Emulatte and try again."
        case (.transport, false):
          return "Emulatte lost its connection to Android. Restart Android and try again."
        default: return failure.localizedDescription
        }
      }
    #endif
    guard let failure = error as? EngineError else { return error.localizedDescription }
    switch failure {
    case .connectionRefused(let result): return LinkRefusal.text(for: result)
    case .untrustedPeer:
      return "Another program answered in place of Android. Emulatte sent it nothing. Stop Android and start it again."
    case .cannotConnect:
      return "Emulatte couldn’t connect to Android. Restart Android and try again."
    case .replyTooLarge: return failure.localizedDescription
    case .noReply:
      return "Android didn’t respond in time. Restart Android and try again."
    case .disconnected, .closed, .transport:
      return "Emulatte lost its connection to Android. Restart Android and try again."
    case .invalidCommand, .socketPathTooLong, .rejected, .protocolViolation:
      return "\(communication) Restart Android and try again. \(RuntimeLabels.report)"
    }
  }

  /// Only the word after the partition is stable. The reason can include local paths.
  public static func message(
    status: Int32, lastError: @autoclosure () -> String?, wasRunning: Bool, canChooseKey: Bool = false
  ) -> String? {
    message(
      EngineRefusal(status: status, lastError: lastError()), wasRunning: wasRunning,
      canChooseKey: canChooseKey)
  }

  public static func message(
    _ refusal: EngineRefusal, wasRunning: Bool, canChooseKey: Bool = false
  ) -> String? {
    if refusal.status == 79 {
      return canChooseKey
        ? "The engine couldn't confirm this instance's boot settings. Use the original engine, image and public key, or restore the complete instance from a backup."
        : "Emulatte couldn’t verify this Android instance’s startup settings. Open it with the copy of Emulatte that created it, or restore the whole instance from a backup."
    }
    guard refusal.status == 78 else { return nil }
    if wasRunning {
      return "Android stopped because it found a damaged block. Restore the whole instance from a backup."
    }
    // A packaged copy can neither select a different key nor run unsigned Android.
    let restore = "Restore the whole instance from a backup. \(RuntimeLabels.startFresh)"
    switch refusal.word(of: "verified boot") {
    case "no-key":
      return canChooseKey
        ? "The Android public key is missing or invalid. Choose a file from avbtool extract_public_key in Android Runtime."
        : RuntimeLabels.cannotVerify
    case "missing":
      return "Android system files or the information needed to verify them are missing. \(restore)"
    case "malformed":
      return "Emulatte can’t read the information needed to verify Android. Update Emulatte and try again."
    case "unsigned":
      return canChooseKey
        ? "Part of this Android image is unsigned. Choose a signed release image. Development images need avo-vmm-dev."
        : "Some Android system files are unsigned. \(restore)"
    case "key":
      return canChooseKey
        ? "A different key signed this Android image. Choose the matching public key in Android Runtime or get the correct image."
        : "This copy of Emulatte can’t verify these Android system files. Use the version of Emulatte they came with."
    case "signature", "hash":
      return "The Android system files are damaged or have changed. \(restore)"
    case "flags":
      return "This version of Android disables verification. \(restore)"
    case "rollback":
      return "This Android version is too old for Emulatte or for this instance. Install a newer Android update if one is available in \(RuntimeLabels.page). The update keeps your apps and data. If no update is available, restore a backup with a supported version."
    default:
      return "Android failed verification. \(RuntimeLabels.retryStart)"
    }
  }
}
