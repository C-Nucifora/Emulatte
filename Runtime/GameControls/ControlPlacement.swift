#if canImport(CoreGraphics)
  import CoreGraphics
#endif
import Foundation
import Observation

/// The launcher and the editor watch the same display, even when the
/// editor covers the game and its last picture is all the window has.
@MainActor
@Observable
package final class PlacementAvailability {
  package var hasLivePicture = false
  package var hasGameSheet = false

  package init() {}

  package func allows(_ profile: ControlProfile?, busy: Bool) -> Bool {
    hasLivePicture && !hasGameSheet && !busy && profile?.hasPositions == true
  }
}

extension ControlProfile {
  /// Motion controls and waits have no location on the picture.
  package var hasPositions: Bool {
    controls.contains { !$0.handles(aspect: 1).isEmpty }
  }

  /// The same order for drawing, picking the frontmost handle and tabbing.
  package var stackedControls: [Control] {
    controls.filter { $0.type == .mouseLook } + controls.filter { $0.type != .mouseLook }
  }
}

package struct PlacementTarget: Hashable, Sendable {
  package let id: String
  package let handle: ControlHandle

  package init(_ id: String, _ handle: ControlHandle) {
    self.id = id
    self.handle = handle
  }
}

/// Coordinates are points from the picture's top left, after letterboxing.
/// A swipe or radius may extend beyond the picture. Keep its grip reachable
/// without shortening the saved gesture.
package struct ControlPlacement: Sendable {
  package let size: CGSize
  package let aspect: Double

  package init(size: CGSize, aspect: Double? = nil) {
    self.size = size
    self.aspect = aspect ?? ControlCanvas(displaySize: size).aspect
  }

  package func position(_ point: ControlPoint) -> CGPoint {
    CGPoint(x: point.x * size.width, y: point.y * size.height)
  }

  package func grip(_ point: ControlPoint) -> CGPoint {
    let p = position(point)
    return CGPoint(x: min(size.width, max(0, p.x)), y: min(size.height, max(0, p.y)))
  }

  package func hitTest(
    _ point: CGPoint, in profile: ControlProfile, sizes: [PlacementTarget: CGSize]
  ) -> PlacementTarget? {
    // A fitted joystick's radius can end exactly on the right edge.
    guard size.width > 0, size.height > 0, point.x >= 0, point.x <= size.width,
      point.y >= 0, point.y <= size.height
    else { return nil }
    for control in profile.stackedControls.reversed() {
      for (handle, spot) in control.handles(aspect: aspect).reversed() {
        let target = PlacementTarget(control.id, handle)
        guard let extent = sizes[target] else { continue }
        let center = grip(spot)
        if abs(point.x - center.x) <= extent.width / 2,
          abs(point.y - center.y) <= extent.height / 2
        {
          return target
        }
      }
      if case .mouseLook(let look) = control.kind {
        let region = look.region
        let x = CGFloat(region.x) * size.width
        let y = CGFloat(region.y) * size.height
        let width = CGFloat(region.width) * size.width
        let height = CGFloat(region.height) * size.height
        let rect = CGRect(x: x, y: y, width: width, height: height)
        if rect.contains(point) { return PlacementTarget(control.id, .body) }
      }
    }
    return nil
  }

  package func next(
    after selection: PlacementTarget?, in profile: ControlProfile, backwards: Bool
  ) -> PlacementTarget? {
    let targets = profile.stackedControls.flatMap { control in
      control.handles(aspect: aspect).map { PlacementTarget(control.id, $0.0) }
    }
    guard let selection, let index = targets.firstIndex(of: selection) else {
      return backwards ? targets.last : targets.first
    }
    return targets[(index + (backwards ? targets.count - 1 : 1)) % targets.count]
  }

  /// A stick starts at its visible position. Pinned grips keep their full reach.
  package func moving(_ control: Control, _ handle: ControlHandle, by delta: CGSize) -> Control {
    guard size.width > 0, size.height > 0,
      let start = control.handles(aspect: aspect).first(where: { $0.0 == handle })?.1
    else { return control }
    var result = control
    result.drag(
      handle,
      to: ControlPoint(
        x: start.x + delta.width / size.width,
        y: start.y + delta.height / size.height),
      aspect: aspect)
    return result
  }
}

/// Placement owns the whole display, including unbound keys and the space
/// between controls. The normal click requirement still applies on return.
package enum GameInputMode: Sendable {
  case play, place

  package func acceptsInput(active: Bool) -> Bool { self == .play && active }

  package func acceptsMapping(focused: Bool, recording: Bool) -> Bool {
    acceptsInput(active: focused) && !recording
  }
}
