import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

/// The last two fields are absent on guests that predate display watches.
package struct GuestDisplayState: Decodable, Sendable, Equatable {
  package let id: Int
  package let port: Int
  package let width: Int
  package let height: Int
  package let rotation: Int?
  package let density: Int?

  package var supportsChanges: Bool { rotation != nil && density != nil }

  /// A port can disappear and return with a different logical id. Both ends
  /// of the mapping must be unique in this snapshot.
  package static func confirmed(on port: Int, in displays: [Self]) -> Self? {
    let matches = displays.filter { $0.port == port }
    guard matches.count == 1, let display = matches.first,
      port == 0 ? display.id == 0 : display.id > 0,
      !displays.contains(where: { $0.id == display.id && $0.port != port })
    else { return nil }
    return display
  }

  /// Android reports accessibility bounds in the current orientation. The
  /// renderer shows the panel, as does TextInputRules.panelRect for the caret.
  package func panelRect(_ bounds: CGRect) -> CGRect? {
    let w = CGFloat(width)
    let h = CGFloat(height)
    switch rotation {
    case 0:
      return bounds
    case 90:
      return CGRect(
        x: w - bounds.maxY, y: bounds.minX, width: bounds.height, height: bounds.width)
    case 180:
      return CGRect(
        x: w - bounds.maxX, y: h - bounds.maxY, width: bounds.width, height: bounds.height)
    case 270:
      return CGRect(
        x: bounds.minY, y: h - bounds.maxX, width: bounds.height, height: bounds.width)
    default:
      return nil
    }
  }
}
