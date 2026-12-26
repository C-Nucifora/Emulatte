import Foundation

#if canImport(CoreGraphics)
  import CoreGraphics
#endif

package enum ControlAxis: CaseIterable, Sendable {
  case row, column
}

/// Identity rather than a coordinate lets a drag keep its current match.
package struct ControlGuide: Equatable, Sendable {
  package let axis: ControlAxis
  package let reference: String

  package init(_ axis: ControlAxis, reference: String) {
    self.axis = axis
    self.reference = reference
  }
}

extension Control {
  /// Only whole controls with a single movable center take part.
  package func alignmentCenter(aspect: Double) -> ControlPoint? {
    switch kind {
    case .tap, .toggle, .turbo, .fire, .joystick, .mouseLook:
      ControlFit(self, aspect: aspect).handles.first?.1
    case .swipe, .pinchRotate, .macro, .tilt, .shake:
      nil
    }
  }

  /// Test the actual position after the editor constrains a stick or region.
  /// Never claim a match the user cannot see.
  package func aligned(_ axis: ControlAxis, with other: Control, aspect: Double) -> Control? {
    guard id != other.id, var target = alignmentCenter(aspect: aspect),
      let reference = other.alignmentCenter(aspect: aspect)
    else { return nil }
    switch axis {
    case .row: target.y = reference.y
    case .column: target.x = reference.x
    }
    var result = self
    result.drag(.body, to: target, aspect: aspect)
    guard let actual = result.alignmentCenter(aspect: aspect),
      actual.coincides(with: target)
    else { return nil }
    return result
  }
}

extension ControlPoint {
  fileprivate func coincides(with point: ControlPoint) -> Bool {
    // Subtracting and adding a region's half-width can change the last bit.
    max(abs(x - point.x), abs(y - point.y)) <= Double.ulpOfOne
  }
}

extension ControlPlacement {
  /// Distances are in points of the canvas being dragged, without its bars.
  /// Each event starts at the unsnapped position so small moves accumulate.
  package func dragging(
    _ origin: Control, _ handle: ControlHandle, by delta: CGSize, in profile: ControlProfile,
    snapping: Bool, option: Bool, keeping previous: [ControlGuide]
  ) -> (control: Control, guides: [ControlGuide]) {
    let free = moving(origin, handle, by: delta)
    guard snapping, !option, handle == .body, delta != .zero, size.width > 0, size.height > 0,
      let center = free.alignmentCenter(aspect: aspect)
    else { return (free, []) }

    struct Candidate {
      let guide: ControlGuide
      let control: Control
      let distance: CGFloat
      let retained: Bool
    }
    let start = position(center)
    var candidates: [Candidate] = []
    var occupied: [ControlPoint] = []
    for other in profile.controls where other.id != origin.id {
      guard let point = other.alignmentCenter(aspect: aspect) else { continue }
      occupied.append(point)
      let target = position(point)
      for axis in ControlAxis.allCases {
        let distance = axis == .row ? abs(start.y - target.y) : abs(start.x - target.x)
        let guide = ControlGuide(axis, reference: other.id)
        let retained = previous.contains(guide)
        if distance <= (retained ? 6 : 4) {
          candidates.append(
            Candidate(guide: guide, control: other, distance: distance, retained: retained))
        }
      }
    }
    // Stable sorting keeps profile order on ties. Try the stronger match
    // first if applying both axes would stack two buttons.
    candidates.sort {
      if $0.retained != $1.retained { return $0.retained }
      return $0.distance < $1.distance
    }
    var result = free
    var guides: [ControlGuide] = []
    for candidate in candidates {
      let axis = candidate.guide.axis
      guard !guides.contains(where: { $0.axis == axis }),
        let next = result.aligned(axis, with: candidate.control, aspect: aspect),
        let point = next.alignmentCenter(aspect: aspect),
        !occupied.contains(where: { point.coincides(with: $0) })
      else { continue }
      guides.append(candidate.guide)
      result = next
      if guides.count == 2 { break }
    }
    // Snapping back onto a fitted stick's original visible center is not
    // an edit. Keep its stored position for a future turn.
    if let first = origin.alignmentCenter(aspect: aspect),
      let last = result.alignmentCenter(aspect: aspect), last.coincides(with: first)
    {
      return (origin, guides)
    }
    return (result, guides)
  }
}
