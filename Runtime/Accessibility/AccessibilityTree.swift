import AppKit
import PlayerCore
import PlayerInput

/// The video rectangle is in screen points, with the origin at bottom left.
struct DisplayGeometry {
  let video: CGRect
  let pixels: CGSize

  func frame(_ edges: GuestAccessibilityNode.Bounds) -> CGRect {
    guard !video.isEmpty, pixels.width > 0, pixels.height > 0,
      edges.right > edges.left, edges.bottom > edges.top
    else { return .zero }
    let x = video.width / pixels.width
    let y = video.height / pixels.height
    let frame = CGRect(
      x: video.minX + CGFloat(edges.left) * x, y: video.maxY - CGFloat(edges.bottom) * y,
      width: (CGFloat(edges.right) - CGFloat(edges.left)) * x,
      height: (CGFloat(edges.bottom) - CGFloat(edges.top)) * y)
    let visible = frame.intersection(video)
    return visible.isEmpty ? .zero : visible
  }
}

struct ElementAction: Sendable {
  let element: ElementState
  let action: GuestAccessibilityAction
  var text: String?
  var selection: [Int]?
}

/// AppKit may read the whole hierarchy synchronously in response to a post.
/// Finish replacing the snapshot before sending the first notification.
@MainActor
final class AccessibilityTree: InputAccessibility {
  weak var host: NSView?
  let geometry: () -> DisplayGeometry
  var send: (ElementAction) -> Void = { _ in }
  /// Almost every action also moves Android's one keyboard to that view's display. Only the key
  /// window may do that, or keys typed in another window would land in this app. The argument
  /// says whether a person asked for the action, which may bring the window forward like a click.
  var canAct: (_ asked: Bool) -> Bool = { _ in true }
  var post: (Any, NSAccessibility.Notification) -> Void = { element, name in
    NSAccessibility.post(element: element, notification: name)
  }
  private var elements: [Int: AndroidElement] = [:]
  private var rootElements: [AndroidElement] = []
  private var sequence: Int?
  private(set) var truncated = false
  var roots: [NSAccessibilityElement] { rootElements }
  private(set) var focusedElement: NSAccessibilityElement?

  init(host: NSView, geometry: @escaping () -> DisplayGeometry) {
    self.host = host
    self.geometry = geometry
  }

  func hitTest(_ point: NSPoint) -> NSAccessibilityElement? {
    let screen = geometry()
    guard screen.video.contains(point) else { return nil }
    // Windows arrive front to back. Descend the first matching branch.
    var candidates = rootElements
    var hit: AndroidElement?
    while let next = candidates.first(where: { element in
      guard let bounds = element.state.node?.bounds else { return false }
      return screen.frame(bounds).contains(point)
    }) {
      hit = next
      candidates = next.state.children
    }
    return hit
  }

  func apply(_ snapshot: GuestAccessibilitySnapshot) {
    if let sequence, snapshot.seq <= sequence { return }
    sequence = snapshot.seq
    let previousFocus = focusedElement
    let previousRoots = rootElements.map(\.state.id)
    var changes: [(Any, NSAccessibility.Notification)] = []
    // AppKit must recheck which fields allow a whole-value replacement.
    var layoutChanged = truncated != snapshot.truncated
    truncated = snapshot.truncated
    var next: [Int: AndroidElement] = [:]
    let nodes = Dictionary(snapshot.nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    rootElements = []
    // A truncated tree can reference omitted children. Visit each id once,
    // even if the guest sent a cycle, repeated root or multiple parents.
    var pending = snapshot.roots.reversed().map { (id: $0, parent: nil as AndroidElement?) }
    while let (id, parent) = pending.popLast() {
      guard id > 0, next[id] == nil, let node = nodes[id] else { continue }
      let element = elements.removeValue(forKey: id) ?? AndroidElement(id: id, tree: self)
      next[id] = element
      if let old = element.state.node {
        if old.role != node.role || old.bounds != node.bounds || old.children != node.children
          || old.rows != node.rows || old.columns != node.columns || old.row != node.row
          || old.column != node.column || old.rowSpan != node.rowSpan || old.columnSpan != node.columnSpan
          || old.actions != node.actions || element.state.parent !== parent
        {
          layoutChanged = true
        }
        if old.label != node.label { changes.append((element, .titleChanged)) }
        if old.value != node.value || old.range != node.range || old.checked != node.checked
          || old.state != node.state || old.expanded != node.expanded || old.isEnabled != node.isEnabled
          || (node.role == .text && old.label != node.label)
          || (node.role == .tab && old.selected != node.selected)
        {
          changes.append((element, .valueChanged))
        }
        if old.selection != node.selection { changes.append((element, .selectedTextChanged)) }
        if old.selected != node.selected {
          if let parent { changes.append((parent, .selectedChildrenChanged)) }
          else if let host { changes.append((host, .selectedChildrenChanged)) }
        }
      } else {
        layoutChanged = true
      }
      element.state.node = node
      element.state.children = []
      element.state.parent = parent
      if let parent { parent.state.children.append(element) } else { rootElements.append(element) }
      for child in node.children.reversed() { pending.append((child, element)) }
    }

    let removed = elements.values
    elements = next
    // Inactive Android windows can remember their own focused descendants.
    // Only the display's focus id identifies the current input target.
    focusedElement = snapshot.focus.flatMap { next[$0] }
    for element in removed { element.state.detach() }
    for element in removed { post(element, .uiElementDestroyed) }
    for (element, name) in changes { post(element, name) }
    if let host, layoutChanged || !removed.isEmpty || previousRoots != rootElements.map(\.state.id) {
      post(host, .layoutChanged)
    }
    if focusedElement !== previousFocus, let target = focusedElement as AnyObject? ?? host {
      post(target, .focusedUIElementChanged)
    }
  }

  func clear() {
    sequence = nil
    truncated = false
    let removed = elements.values
    elements = [:]
    rootElements = []
    let hadFocus = focusedElement != nil
    focusedElement = nil
    for element in removed { element.state.detach() }
    for element in removed { post(element, .uiElementDestroyed) }
    if let host, !removed.isEmpty {
      post(host, .layoutChanged)
      if hadFocus { post(host, .focusedUIElementChanged) }
    }
  }
}
