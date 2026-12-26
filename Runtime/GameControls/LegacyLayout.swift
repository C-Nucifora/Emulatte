import Foundation
import RecordIO

// The format saved by the app before profiles, as read from the code.
//
// `PlayerInput.TouchBinding` has `keyCode` (a Mac virtual key code, UInt16),
// `label` (the text on the editor's marker) and `x` and `y` (fractions of the
// visible Android frame, origin top left). `DisplayWindow` stores a JSON array
// of them in `UserDefaults` under `touchBindings`, in the defaults domain of
// each app's launcher, so each app has its own layout. A separate Bool,
// `usesGameControls`, says whether the layout is switched on. There is no
// version number.
//
// `InputView` holds one finger on (x, y) while the key is held. When two
// entries share a key, the first one wins. `EngineCommand` moves positions
// outside 0 to 1 to the nearest edge.

/// One entry of the old array. The members match `PlayerInput.TouchBinding`.
public struct LegacyTouchBinding: Codable, Equatable, Sendable {
  public var keyCode: UInt16
  public var label: String
  public var x: Double
  public var y: Double

  public init(keyCode: UInt16, label: String, x: Double, y: Double) {
    self.keyCode = keyCode
    self.label = label
    self.x = x
    self.y = y
  }
}

extension ControlProfile {
  /// Each entry becomes a tap button, in the same order. Order keeps the rule
  /// that the first entry for a key wins. Positions outside the picture move to
  /// its edge, which is where the old code touched them.
  ///
  /// `usesGameControls` is not part of a profile. The host keeps it.
  public init(name: String, legacy: [LegacyTouchBinding]) {
    func unit(_ value: Double) -> Double { value.isNaN ? 0 : min(max(value, 0), 1) }
    self.init(
      name: name,
      controls: legacy.enumerated().map { index, entry in
        Control(
          id: "legacy-\(index)", label: entry.label,
          kind: .tap(
            ButtonControl(
              at: ControlPoint(x: unit(entry.x), y: unit(entry.y)),
              bindings: [.key(entry.keyCode)])))
      })
  }

  /// Converts the stored `touchBindings` data.
  public init(name: String, legacyData: Data) throws(ProfileError) {
    let entries: [LegacyTouchBinding]
    do {
      guard legacyData.count <= 4 << 20 else { throw JSONScan.Failure.tooLarge }
      let scan = try JSONScan.read(legacyData, maxValues: 8_192, maxArray: 1_024)
      guard scan.arrayLength != nil else { throw JSONScan.Failure.malformed }
      entries = try JSONDecoder().decode([LegacyTouchBinding].self, from: legacyData)
    } catch {
      throw .unreadable(error.localizedDescription)
    }
    self.init(name: name, legacy: entries)
  }
}
