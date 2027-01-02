import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

extension CGSize {
  fileprivate var isPositiveAndFinite: Bool {
    width > 0 && height > 0 && width.isFinite && height.isFinite
  }
}

extension CGRect {
  fileprivate func hasContent(below titleHeight: CGFloat) -> Bool {
    titleHeight >= 0 && size.isPositiveAndFinite && size.height > titleHeight
      && origin.x.isFinite && origin.y.isFinite && maxX.isFinite && maxY.isFinite
  }
}

package enum WindowGeometry {
  /// AppKit supplies the part of the screen occupied by the tile. The OS may
  /// have already removed the camera housing from this rectangle.
  package static func fullScreenContent(_ content: CGRect, safeFrame: CGRect) -> CGRect {
    let visible = content.intersection(safeFrame)
    return visible.isEmpty ? content : visible
  }

  /// Swap only the content. Keep the title bar and the frame limits on their original axes.
  package static func turnedFrame(
    _ frame: CGRect, in visible: CGRect, titleHeight: CGFloat, lockedAspect: CGSize?,
    minimum: CGSize = .zero, maximum: CGSize? = nil
  ) -> CGRect? {
    guard frame.hasContent(below: titleHeight), visible.hasContent(below: titleHeight)
    else { return nil }
    let content = CGSize(width: frame.width, height: frame.height - titleHeight)
    let aspect = lockedAspect ?? content
    guard content.width != content.height, aspect.isPositiveAndFinite else { return nil }
    let bounds = CGSize(
      width: min(visible.width, maximum?.width ?? visible.width),
      height: min(visible.height, maximum?.height ?? visible.height))
    guard bounds.width >= minimum.width, bounds.height >= minimum.height,
      bounds.width > 0, bounds.height > titleHeight
    else { return nil }
    let scale = sqrt(content.width * content.height / (aspect.width * aspect.height))
    guard scale.isFinite, scale > 0 else { return nil }
    let lower = max(minimum.width / aspect.height, (minimum.height - titleHeight) / aspect.width)
    let upper = min(bounds.width / aspect.height, (bounds.height - titleHeight) / aspect.width)
    guard lower <= upper || lockedAspect == nil else { return nil }
    let fit = min(max(lower, scale), upper)
    var size = CGSize(width: aspect.height * fit, height: aspect.width * fit)
    if fit != scale {
      size.width = size.width.rounded()
      size.height = size.height.rounded()
    }
    // When the exact ratio cannot fit, only an unlocked window may stretch.
    if lower > upper {
      size.width = max(size.width, minimum.width)
      size.height = max(size.height, minimum.height - titleHeight)
    }
    guard size.width != size.height, (size.width > size.height) != (content.width > content.height)
    else { return nil }
    size.height += titleHeight
    guard size.width >= minimum.width, size.height >= minimum.height,
      size.width <= bounds.width, size.height <= bounds.height
    else { return nil }
    // Round the displacement so an odd difference reverses exactly on the second turn.
    let centered = CGRect(
      x: frame.minX + ((frame.width - size.width) / 2).rounded(),
      y: frame.minY + ((frame.height - size.height) / 2).rounded(),
      width: size.width, height: size.height)
    let target = position(centered, in: visible)
    return target.hasContent(below: titleHeight) ? target : nil
  }

  /// Leave the Space or Split View tile alone. Fit the opposite orientation inside it.
  package static func orientedContent(_ rect: CGRect, landscape: Bool?) -> CGRect {
    guard let landscape, !rect.isEmpty, (rect.width > rect.height) != landscape else {
      return rect
    }
    return fit(CGSize(width: rect.height, height: rect.width), in: rect, titleHeight: 0)
  }

  package static func fit(_ pixels: CGSize, in visible: CGRect, titleHeight: CGFloat) -> CGRect {
    fittedFrame(pixels, in: visible, titleHeight: titleHeight) ?? visible
  }

  /// A very thin window can lose its last point of content when fitted to a smaller screen.
  fileprivate static func fittedFrame(
    _ pixels: CGSize, in visible: CGRect, titleHeight: CGFloat
  ) -> CGRect? {
    guard pixels.isPositiveAndFinite, visible.hasContent(below: titleHeight) else { return nil }
    let scale = min(visible.width / pixels.width, (visible.height - titleHeight) / pixels.height)
    guard scale.isFinite else { return nil }
    // Screen edges can fall between whole points on a scaled display.
    let size = CGSize(
      width: min((pixels.width * scale).rounded(), visible.width),
      height: min((pixels.height * scale).rounded() + titleHeight, visible.height))
    let result = position(centered(size, in: visible), in: visible)
    return result.hasContent(below: titleHeight) ? result : nil
  }

  package static func actualSize(
    _ pixels: CGSize, scale: CGFloat, frame: CGRect, visible: CGRect, titleHeight: CGFloat
  ) -> CGRect {
    let size = CGSize(width: pixels.width / scale, height: pixels.height / scale + titleHeight)
    return position(centered(size, in: frame), in: visible)
  }

  /// About the height of a title bar, so every window below keeps one in reach.
  static let cascadeStep: CGFloat = 28

  /// Two windows can land in the centre of the same screen after another is unplugged.
  /// A normal window cannot come forward through a floating one, even when selected.
  package static func cascaded(
    _ frame: CGRect, among others: [(frame: CGRect, alwaysOnTop: Bool)], in visible: CGRect,
    titleHeight: CGFloat, alwaysOnTop: Bool
  ) -> CGRect {
    let frames = others.map(\.frame)
    let placed = cascaded(frame, among: frames, in: visible)
    let floating = others.filter { $0.alwaysOnTop && $0.frame.intersects(visible) }
      .map(\.frame).sorted { $0.minX < $1.minX }

    // Look for a continuous drag area between the floating windows, from left to right.
    func reachable(_ window: CGRect, below blockers: [CGRect]) -> Bool {
      let title = window.divided(atDistance: titleHeight, from: .maxYEdge).slice
      let bar = title.intersection(visible)
      guard !bar.isEmpty, bar.height == titleHeight else { return false }
      let width = min(window.width, WindowPlacement.reachableTitleWidth)
      var start = bar.minX
      for blocker in blockers where !blocker.intersection(bar).isEmpty {
        if blocker.minX - start >= width { return true }
        start = max(start, blocker.maxX)
      }
      return bar.maxX - start >= width
    }

    // Only protect bars that the user can reach before this window opens.
    let neighbours = alwaysOnTop
      ? others.filter { !$0.alwaysOnTop && reachable($0.frame, below: floating) }.map(\.frame)
      : floating
    func canPlace(_ candidate: CGRect) -> Bool {
      if !alwaysOnTop { return reachable(candidate, below: floating) }
      let blockers = (floating + [candidate]).sorted { $0.minX < $1.minX }
      return neighbours.allSatisfy { reachable($0, below: blockers) }
    }
    guard !neighbours.isEmpty, !canPlace(placed) else { return placed }

    // Try each edge and the corners where two windows leave a gap.
    let xs = [placed.minX] + neighbours.flatMap { [$0.maxX, $0.minX - frame.width] }
    let ys = [placed.minY] + neighbours.flatMap { [$0.minY - frame.height, $0.maxY] }
    var reachableFrame: CGRect?
    for y in ys {
      for x in xs {
        let rect = CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
        let candidate = position(rect, in: visible)
        guard canPlace(candidate) else { continue }
        if !sharesCorner(candidate, with: frames) { return candidate }
        // An ordinary window can come to the front even if its corner overlaps.
        if reachableFrame == nil { reachableFrame = candidate }
      }
    }
    return reachableFrame ?? placed
  }

  private static func sharesCorner(_ rect: CGRect, with others: [CGRect]) -> Bool {
    let clearance = cascadeStep / 2
    return others.contains {
      abs($0.minX - rect.minX) < clearance && abs($0.maxY - rect.maxY) < clearance
    }
  }

  /// Moves a new window down and to the right until its top left corner is clear
  /// of `others`. At the edge of the screen the next column starts at the top.
  package static func cascaded(_ frame: CGRect, among others: [CGRect], in visible: CGRect)
    -> CGRect
  {
    let clearance = cascadeStep / 2
    var result = frame
    for _ in others {
      guard sharesCorner(result, with: others) else { return result }
      result.origin.x += cascadeStep
      result.origin.y -= cascadeStep
      if result.minY < visible.minY { result.origin.y = visible.maxY - result.height }
      if result.maxX > visible.maxX { result.origin.x = visible.minX }
    }

    // A full step can wrap back to an occupied corner. Any free window can slide
    // right and then down until it meets the screen edge or another title bar.
    guard sharesCorner(result, with: others) else { return result }
    let xs = [visible.maxX - frame.width] + others.map { $0.minX - clearance }
    let ys = [visible.minY] + others.map { $0.maxY + clearance - frame.height }
    for x in xs {
      for y in ys {
        let rect = CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
        let candidate = position(rect, in: visible)
        if !sharesCorner(candidate, with: others) { return candidate }
      }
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
  package let alwaysOnTop: Bool
  package var interfaceSize: InterfaceSize?

  package init(
    frame: CGRect, screen: WindowScreen, lockedAspect: CGSize?, interfaceSize: InterfaceSize? = nil,
    alwaysOnTop: Bool = false
  ) {
    self.frame = frame
    self.screen = screen
    self.lockedAspect = lockedAspect
    self.interfaceSize = interfaceSize
    self.alwaysOnTop = alwaysOnTop
  }

  package init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    frame = try values.decode(CGRect.self, forKey: .frame)
    screen = try values.decode(WindowScreen.self, forKey: .screen)
    lockedAspect = try values.decodeIfPresent(CGSize.self, forKey: .lockedAspect)
    // A bad density should only reset the interface size.
    interfaceSize = try? values.decode(InterfaceSize.self, forKey: .interfaceSize)
    alwaysOnTop = try values.decodeIfPresent(Bool.self, forKey: .alwaysOnTop) ?? false
  }

  /// The width of title bar that must stay on the screen. The three window buttons
  /// take up about 70 points, which leaves some bar beside them to drag.
  static let reachableTitleWidth: CGFloat = 100

  package func restoredFrame(
    screens: [WindowScreen], main: WindowScreen, titleHeight: CGFloat
  ) -> CGRect? {
    let match = screens.first { $0.id == screen.id }
    let visible = (match ?? main).visible
    guard frame.hasContent(below: titleHeight), visible.hasContent(below: titleHeight),
      lockedAspect?.isPositiveAndFinite ?? true
    else { return nil }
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
      guard let fitted = WindowGeometry.fittedFrame(aspect, in: visible, titleHeight: titleHeight)
      else { return nil }
      size = fitted.size
    }
    guard match != nil else {
      return WindowGeometry.position(WindowGeometry.centered(size, in: visible), in: visible)
    }
    // Keep the offset from the top left when the display arrangement changes.
    guard screen.visible.hasContent(below: 0) else { return nil }
    let moved = CGRect(
      x: visible.minX + (frame.minX - screen.visible.minX),
      y: visible.maxY + (frame.maxY - screen.visible.maxY) - size.height,
      width: size.width, height: size.height)
    return WindowGeometry.position(moved, in: visible)
  }
}

/// The size of an app window that has none saved: a phone's 9:16.
package enum FirstWindowSize {
  /// At 9:16 this keeps the width at or under 599 pt, below Android's 600 dp tablet layout at the
  /// default interface size.
  package static let tallest: CGFloat = 1064
  /// The share of the screen's visible height that a shorter screen gives it. A guess.
  static let share: CGFloat = 0.8

  package static func on(visibleHeight: CGFloat) -> CGSize {
    let height = min(tallest, visibleHeight * share)
    return CGSize(width: (height * 9 / 16).rounded(), height: height.rounded())
  }
}
