import Foundation

public enum BootFailure {
  /// Only the word after the partition is stable. The reason can include local paths.
  public static func message(status: Int32, lastError: @autoclosure () -> String?, wasRunning: Bool)
    -> String?
  {
    if status == 79 {
      return "The engine couldn't confirm this instance's boot settings. Use the original engine, image and public key, or restore the complete instance from a backup."
    }
    guard status == 78 else { return nil }
    if wasRunning {
      return "Android stopped because it found a damaged block. Download the signed image again and restore the instance from a good backup."
    }
    let fallback = "The Android image failed verification. Check the public key in Runtime and download the signed image again."
    let prefix = "error: verified boot: "
    guard let line = lastError(), line.hasPrefix(prefix) else { return fallback }
    let fields = line.dropFirst(prefix.count).split(separator: ":", maxSplits: 2)
    guard fields.count == 3 else { return fallback }
    switch fields[1].trimmingCharacters(in: .whitespaces) {
    case "no-key":
      return "The Android public key is missing or isn't one. Choose a file from avbtool extract_public_key in Runtime. If Emulatte uses its built-in key, reinstall Emulatte."
    case "missing":
      return "An Android image file or its verification data is missing. Download the complete signed image again."
    case "malformed":
      return "Emulatte can't read the image's verification data. Update Emulatte and download the signed image again."
    case "unsigned":
      return "Part of this Android image is unsigned. Choose a signed release image. Development images need avo-vmm-dev."
    case "key":
      return "A different key signed this Android image. Choose the matching public key in Runtime or get the correct image."
    case "signature", "hash":
      return "The Android image is damaged or has changed. Download the signed image again from its publisher."
    case "flags":
      return "This Android image disables verification. Choose a release image with verification enabled."
    case "rollback":
      return "This Android image is too old for this instance or for this version of Emulatte. Use a newer image. If the instance already has it, restore the complete instance from a backup."
    default: return fallback
    }
  }
}
