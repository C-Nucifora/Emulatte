#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation

package enum WindowGeometry {
  /// AppKit supplies the part of the screen occupied by the tile. The OS may
  /// have already removed the camera housing from this rectangle.
  package static func fullScreenContent(_ content: CGRect, safeFrame: CGRect) -> CGRect {
    let visible = content.intersection(safeFrame)
    return visible.isEmpty ? content : visible
  }

  /// Swap only the content. Preserve its area unless the screen requires a smaller window.
  package static func turnedFrame(
    _ frame: CGRect, in visible: CGRect, titleHeight: CGFloat, lockedAspect: CGSize?
  ) -> CGRect {
    let content = CGSize(width: frame.width, height: frame.height - titleHeight)
    let aspect = lockedAspect ?? content
    let scale = sqrt(content.width * content.height / (aspect.width * aspect.height))
    let size = CGSize(width: aspect.height * scale, height: aspect.width * scale + titleHeight)
    let fitted = size.width > visible.width || size.height > visible.height
      ? fit(CGSize(width: aspect.height, height: aspect.width), in: visible,
            titleHeight: titleHeight).size : size
    return position(centered(fitted, in: frame), in: visible)
  }

  /// Leave the Space or Split View tile alone. Fit the opposite orientation inside it.
  package static func orientedContent(_ rect: CGRect, landscape: Bool?) -> CGRect {
    guard let landscape, !rect.isEmpty, (rect.width > rect.height) != landscape else {
      return rect
    }
    return fit(CGSize(width: rect.height, height: rect.width), in: rect, titleHeight: 0)
  }

  package static func fit(_ pixels: CGSize, in visible: CGRect, titleHeight: CGFloat) -> CGRect {
    guard pixels.width > 0, pixels.height > 0, visible.height > titleHeight else { return visible }
    let scale = min(visible.width / pixels.width, (visible.height - titleHeight) / pixels.height)
    let size = CGSize(
      width: (pixels.width * scale).rounded(),
      height: (pixels.height * scale).rounded() + titleHeight)
    return centered(size, in: visible)
  }

  package static func actualSize(
    _ pixels: CGSize, scale: CGFloat, frame: CGRect, visible: CGRect, titleHeight: CGFloat
  ) -> CGRect {
    let size = CGSize(width: pixels.width / scale, height: pixels.height / scale + titleHeight)
    return position(centered(size, in: frame), in: visible)
  }

  /// About the height of a title bar, so every window below keeps one in reach.
  static let cascadeStep: CGFloat = 28

  /// Moves a new window down and to the right until its top left corner is clear
  /// of `others`. At the edge of the screen the next column starts at the top.
  package static func cascaded(_ frame: CGRect, among others: [CGRect], in visible: CGRect)
    -> CGRect
  {
    var result = frame
    // Each step rules out one corner, so this many always find a free one.
    for _ in others {
      let isTaken = others.contains {
        abs($0.minX - result.minX) < cascadeStep / 2 && abs($0.maxY - result.maxY) < cascadeStep / 2
      }
      guard isTaken else { break }
      result.origin.x += cascadeStep
      result.origin.y -= cascadeStep
      if result.minY < visible.minY { result.origin.y = visible.maxY - result.height }
      if result.maxX > visible.maxX { result.origin.x = visible.minX }
    }
    return result
  }

  static func centered(_ size: CGSize, in rect: CGRect) -> CGRect {
    CGRect(
      x: (rect.midX - size.width / 2).rounded(), y: (rect.midY - size.height / 2).rounded(),
      width: size.width, height: size.height)
  }

  /// Leave the title bar reachable even for an oversized Actual Size window.
  static func position(_ frame: CGRect, in visible: CGRect) -> CGRect {
    CGRect(
      x: max(visible.minX, min(frame.minX, visible.maxX - frame.width)),
      y: min(visible.maxY - frame.height, max(frame.minY, visible.minY)),
      width: frame.width, height: frame.height)
  }
}

package struct WindowScreen: Codable, Equatable {
  let id: String
  let visible: CGRect

  package init(id: String, visible: CGRect) {
    self.id = id
    self.visible = visible
  }
}

package struct WindowPlacement: Codable, Equatable {
  let frame: CGRect
  let screen: WindowScreen
  package let lockedAspect: CGSize?

  package var interfaceSize: InterfaceSize?

  package init(
    frame: CGRect, screen: WindowScreen, lockedAspect: CGSize?, interfaceSize: InterfaceSize? = nil
  ) {
    self.frame = frame
    self.screen = screen
    self.lockedAspect = lockedAspect
    self.interfaceSize = interfaceSize
  }

  /// The width of title bar that must stay on the screen. The three window buttons
  /// take up about 70 points, which leaves some bar beside them to drag.
  static let reachableTitleWidth: CGFloat = 100

  package func restoredFrame(
    screens: [WindowScreen], main: WindowScreen, titleHeight: CGFloat
  ) -> CGRect? {
    guard frame.size.width > 0, frame.size.height > titleHeight,
      lockedAspect.map({ $0.width > 0 && $0.height > 0 }) ?? true
    else { return nil }
    let match = screens.first { $0.id == screen.id }
    let visible = (match ?? main).visible
    guard visible.width > 0, visible.height > titleHeight else { return nil }
    // A user can leave the bottom offscreen or straddle two displays.
    let reachable = min(frame.maxX, visible.maxX) - max(frame.minX, visible.minX)
    if match == screen, frame.maxY <= visible.maxY, frame.maxY - titleHeight >= visible.minY,
      reachable >= min(frame.width, Self.reachableTitleWidth)
    {
      return frame
    }
    var size = frame.size
    if size.width > visible.width || size.height > visible.height {
      let aspect = lockedAspect ?? CGSize(width: size.width, height: size.height - titleHeight)
      size = WindowGeometry.fit(aspect, in: visible, titleHeight: titleHeight).size
    }
    guard match != nil else { return WindowGeometry.centered(size, in: visible) }
    // Keep the offset from the top left when the display arrangement changes.
    let moved = CGRect(
      x: visible.minX + (frame.minX - screen.visible.minX),
      y: visible.maxY + (frame.maxY - screen.visible.maxY) - size.height,
      width: size.width, height: size.height)
    return WindowGeometry.position(moved, in: visible)
  }
}
