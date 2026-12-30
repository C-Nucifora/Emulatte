import Foundation
#if canImport(CoreGraphics)
  import CoreGraphics
#endif

/// One synthetic finger per virtual window. Android supplies the fling on lift.
package struct VirtualScroll {
  package enum Phase {
    case began, changed, ended, cancelled, discrete, momentum
  }

  package enum Touch: Equatable {
    case down(CGPoint)
    case move(CGPoint)
    case up(CGPoint)
    case cancel(CGPoint)
  }

  private enum State {
    case idle, ignored
    case pending(start: CGPoint, current: CGPoint)
    case dragging(CGPoint)
  }

  private var state = State.idle
  private var previousContent: CGRect?

  package init() {}

  package var isDragging: Bool {
    if case .dragging = state { return true }
    return false
  }

  /// The host already releases guest input on focus or placement loss and resize.
  package mutating func reset() {
    state = .idle
    previousContent = nil
  }

  /// Pass AppKit's scrolling deltas and the fitted picture in bottom-left view points.
  /// Use momentum for any momentum phase and discrete for a wheel without phases.
  package mutating func handle(
    _ phase: Phase, at pointer: CGPoint, in content: CGRect, dx: CGFloat, dy: CGFloat,
    precise: Bool
  ) -> [Touch] {
    let valid =
      !content.isInfinite && content.size.width > 0 && content.size.height > 0
      && content.minX.isFinite && content.minY.isFinite
      && content.maxX.isFinite && content.maxY.isFinite
      && content.minX < content.maxX && content.minY < content.maxY
    // A lift or cancellation also uses the current picture.
    if valid, let old = previousContent, old != content { refit(from: old, to: content) }

    var touches: [Touch] = []
    switch phase {
    case .cancelled:
      return finish(cancelled: true)
    case .momentum:
      return finish(cancelled: false)
    case .began, .discrete:
      touches = finish(cancelled: true)
    case .changed:
      break
    case .ended:
      if case .idle = state { return [] }
    }

    guard valid else {
      touches += finish(cancelled: true)
      if phase == .began || phase == .changed { state = .ignored }
      return touches
    }
    previousContent = content
    if case .idle = state {
      // A changed event can be the first one we see. A gesture that started in
      // a bar stays there even if the pointer crosses into the picture.
      if (content.minX...content.maxX).contains(pointer.x),
        (content.minY...content.maxY).contains(pointer.y)
      {
        state = .pending(start: pointer, current: pointer)
      } else {
        state = .ignored
      }
    }

    // Match InputView's 40 view points per wheel line and vertical direction.
    let unit: CGFloat = precise ? 1 : 40
    touches += move(dx: dx * unit, dy: -dy * unit, in: content, wheel: phase == .discrete)
    if phase == .ended || phase == .discrete {
      touches += finish(cancelled: false)
    }
    return touches
  }

  /// During live resize the same guest frame moves before Android gets a new size.
  private mutating func refit(from old: CGRect, to content: CGRect) {
    // Guest pixels count down and right from the top left. Rounding towards
    // that corner in either step can move a boundary into the previous pixel.
    func offset(_ value: CGFloat, from: CGFloat, to: CGFloat) -> CGFloat {
      let scaled = value * to
      guard scaled.isFinite else { return value / from * to }
      let result = scaled / from
      // Subtract the same rounded product from both sides so the comparison
      // keeps the low bits through repeated resizes.
      let wanted = (-scaled).addingProduct(value, to)
      let actual = (-scaled).addingProduct(result, from)
      return actual < wanted ? result.nextUp : result
    }
    func point(_ p: CGPoint) -> CGPoint {
      let dx = offset(p.x - old.minX, from: old.width, to: content.width)
      let dy = offset(old.maxY - p.y, from: old.height, to: content.height)
      let x = content.minX + dx
      let y = content.maxY - dy
      return CGPoint(
        x: x - content.minX < dx ? x.nextUp : x,
        y: content.maxY - y < dy ? y.nextDown : y)
    }
    switch state {
    case .pending(let start, let current):
      state = .pending(start: point(start), current: point(current))
    case .dragging(let current): state = .dragging(point(current))
    case .idle, .ignored: break
    }
  }

  private mutating func move(dx: CGFloat, dy: CGFloat, in content: CGRect, wheel: Bool) -> [Touch] {
    guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return [] }
    let current: CGPoint
    switch state {
    case .idle, .ignored: return []
    case .pending(_, let point), .dragging(let point): current = point
    }
    // Match InputView's tap threshold. A single wheel notch must clear it on its own.
    let slop = min(content.width, content.height) * 0.03
    var next = CGPoint(x: current.x + dx, y: current.y + dy)
    if wheel {
      if abs(dx) > abs(dy) {
        next.x += dx < 0 ? -slop : slop
      } else {
        next.y += dy < 0 ? -slop : slop
      }
    }
    next.x = min(max(next.x, content.minX), content.maxX)
    next.y = min(max(next.y, content.minY), content.maxY)
    guard next != current else { return [] }
    if case .pending(let start, _) = state {
      guard hypot(next.x - start.x, next.y - start.y) >= slop else {
        state = .pending(start: start, current: next)
        return []
      }
      state = .dragging(next)
      return [.down(start), .move(next)]
    }
    state = .dragging(next)
    return [.move(next)]
  }

  private mutating func finish(cancelled: Bool) -> [Touch] {
    defer { reset() }
    guard case .dragging(let point) = state else { return [] }
    return [cancelled ? .cancel(point) : .up(point)]
  }
}
