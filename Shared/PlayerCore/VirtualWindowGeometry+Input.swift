import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

extension VirtualWindowGeometry {
  /// Pass the point and the current frame's drawn rectangle in bottom-left window points.
  /// The buffer already has the guest's current orientation. Its first row is at the top.
  public func touchPixel(
    at point: CGPoint, in content: CGRect, for action: VirtualTouchAction
  ) -> (x: Int, y: Int)? {
    guard isValid, point.x.isFinite, point.y.isFinite, !content.isInfinite,
      content.size.width > 0, content.size.height > 0,
      content.minX.isFinite, content.minY.isFinite, content.maxX.isFinite, content.maxY.isFinite,
      content.minX < content.maxX, content.minY < content.maxY
    else { return nil }

    // Include all four edges. Only an existing contact can travel into the bars.
    if action == .down {
      guard (content.minX...content.maxX).contains(point.x),
        (content.minY...content.maxY).contains(point.y)
      else { return nil }
    }

    func pixel(_ offset: CGFloat, length: CGFloat, count: Int) -> Int {
      if offset <= 0 { return 0 }
      // Multiply first so exact pixel boundaries at 1x and 2x stay exact.
      let scaled = offset * CGFloat(count)
      let index = scaled.isFinite ? scaled / length : offset / length * CGFloat(count)
      return Int(min(CGFloat(count - 1), index))
    }

    let x =
      point.x >= content.maxX
      ? width - 1 : pixel(point.x - content.minX, length: content.width, count: width)
    let y =
      point.y <= content.minY
      ? height - 1 : pixel(content.maxY - point.y, length: content.height, count: height)
    return (x, y)
  }
}
