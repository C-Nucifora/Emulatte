import Foundation

/// The oldest Android that this app takes. Tools/Release/package.sh writes both
/// numbers to Info.plist, which the app's signature covers. Any program of this Mac
/// user can edit or delete the records in the support folder, so those can't say it.
struct ReleaseFloors: Equatable, Sendable {
  static let sequenceKey = "EmulatteMinimumImageSequence"
  static let rollbackKey = "EmulatteMinimumRollbackIndex"

  /// For downloads and for new instances.
  let imageSequence: Int
  /// For every start. The engine compares it with each signed part of the images.
  let rollbackIndex: Int

  /// Nil in a development build that has neither. A release must have both.
  static func read(_ info: [String: Any], isRelease: Bool) throws -> Self? {
    if !isRelease, info[sequenceKey] == nil, info[rollbackKey] == nil { return nil }
    guard let sequence = number(info[sequenceKey]), let index = number(info[rollbackKey]) else {
      throw PlayerError(
        "This copy of Emulatte doesn't say which Android images are too old for it. Reinstall Emulatte.")
    }
    return Self(imageSequence: sequence, rollbackIndex: index)
  }

  /// A plist can hold true, 1.5 or the text "5" there.
  private static func number(_ value: Any?) -> Int? {
    guard let value = value as? NSNumber, CFGetTypeID(value) == CFNumberGetTypeID(),
      !CFNumberIsFloatType(value), let number = Int(exactly: value), (1...1 << 53).contains(number)
    else { return nil }
    return number
  }
}

extension BundledRuntime {
  func floors(isRelease: Bool) throws -> ReleaseFloors? {
    let plist = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist"))
    return try ReleaseFloors.read(plist as? [String: Any] ?? [:], isRelease: isRelease)
  }
}
