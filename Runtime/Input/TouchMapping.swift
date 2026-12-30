import EngineClient
import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

/// Where a guest display appears in a view, aspect fitted and centered, and how
/// points in the view become touches. The view's origin is at the bottom left.
struct TouchMapping {
  let video: CGRect
  private let center: CGPoint

  init(source: CGSize, bounds: CGRect) {
    center = CGPoint(x: bounds.midX, y: bounds.midY)
    guard source.width > 0, source.height > 0 else {
      video = .zero
      return
    }
    // Keep the fitted axis flush. Rounding it down can put an edge click in a bar.
    let size = CGSize(
      width: min(bounds.width, bounds.height * source.width / source.height),
      height: min(bounds.height, bounds.width * source.height / source.width))
    video = CGRect(
      x: bounds.minX + (bounds.width - size.width) / 2,
      y: bounds.minY + (bounds.height - size.height) / 2,
      width: size.width, height: size.height)
  }

  /// Fractions of the display from its top left. The engine command moves points
  /// outside the display to its nearest edge.
  func contact(id: UInt32, at point: CGPoint) -> TouchContact? {
    guard !video.isEmpty else { return nil }
    // Subtract the view center first so a fractional inset cannot shift a centered
    // click. Divide last to keep other half steps on the engine's rounding boundary.
    let x = (point.x - center.x) + video.width / 2
    let y = (center.y - point.y) + video.height / 2
    return TouchContact(id: id, x: x / video.width, y: y / video.height)
  }
}
