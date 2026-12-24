import CoreGraphics
import EngineClient

/// Where a guest display appears in a view, aspect fitted and centered, and how
/// points in the view become touches. The view's origin is at the bottom left.
struct TouchMapping {
  let video: CGRect

  init(source: CGSize, bounds: CGRect) {
    guard source.width > 0, source.height > 0 else {
      video = .zero
      return
    }
    let scale = min(bounds.width / source.width, bounds.height / source.height)
    let size = CGSize(width: source.width * scale, height: source.height * scale)
    video = CGRect(
      x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
      width: size.width, height: size.height)
  }

  /// Fractions of the display from its top left. The engine command moves points
  /// outside the display to its nearest edge.
  func contact(id: UInt32, at point: CGPoint) -> TouchContact? {
    guard !video.isEmpty else { return nil }
    return TouchContact(
      id: id, x: (point.x - video.minX) / video.width, y: (video.maxY - point.y) / video.height)
  }
}
