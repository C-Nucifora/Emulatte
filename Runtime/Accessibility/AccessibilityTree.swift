import AppKit
import PlayerCore
import PlayerInput

/// The video rectangle is in screen points, with the origin at bottom left.
/// The window probe supplies its own video rectangle.
package struct DisplayGeometry {
  let video: CGRect
  let pixels: CGSize
  var panel: GuestDisplayState?

  // The window probe has no display watch.
  package init(video: CGRect, pixels: CGSize, panel: GuestDisplayState? = nil) {
    self.video = video
    self.pixels = pixels
    self.panel = panel
  }

  func frame(_ edges: GuestAccessibilityNode.Bounds) -> CGRect {
    guard !video.isEmpty, pixels.width > 0, pixels.height > 0,
      edges.right > edges.left, edges.bottom > edges.top
    else { return .zero }
    var rect = CGRect(
      x: CGFloat(edges.left), y: CGFloat(edges.top),
      width: CGFloat(edges.right) - CGFloat(edges.left),
      height: CGFloat(edges.bottom) - CGFloat(edges.top))
    if let panel {
      // A mode change and its first picture travel on different connections.
      guard pixels == CGSize(width: panel.width, height: panel.height),
        let projected = panel.panelRect(rect)
      else { return .zero }
      rect = projected
    }
    let x = video.width / pixels.width
    let y = video.height / pixels.height
    let frame = CGRect(
      x: video.minX + rect.minX * x, y: video.maxY - rect.maxY * y,
      width: rect.width * x, height: rect.height * y)
    let visible = frame.intersection(video)
    return visible.isEmpty ? .zero : visible
  }
}

@MainActor
final class ElementAction {
  let element: ElementState
  let action: GuestAccessibilityAction
  let text: String?
  let selection: [Int]?
  let pressed: Bool
  private let role: GuestAccessibilityNode.Role?
  private let password: Bool
  private let link: InlineLinkTarget?

  init(
    element: ElementState, action: GuestAccessibilityAction, text: String? = nil,
    selection: [Int]? = nil, pressed: Bool = false, link: InlineLinkTarget? = nil
  ) {
    self.element = element
    self.action = action
    self.text = text
    self.selection = selection
    self.pressed = pressed
    self.link = link
    role = element.node?.role
    password = element.node?.password == true
  }

  var hasSameTarget: Bool {
    guard let node = element.node, node.isEnabled, element.tree != nil else { return false }
    return node.role == role && (node.password == true) == password
  }

  var canSend: Bool {
    guard hasSameTarget, element.offers(action, link: link) else { return false }
    if let selection {
      return selection.count == 2 && selection[0] >= 0 && selection[0] <= selection[1]
        && selection[1] <= (element.node?.value?.utf16.count ?? 0)
    }
    return true
  }
}

/// AppKit may read the whole hierarchy synchronously in response to a post.
/// Finish replacing the snapshot before sending the first notification.
/// The window probe uses the same tree as the player.
@MainActor
package final class AccessibilityTree: InputAccessibility {
  weak var host: NSView?
  let geometry: () -> DisplayGeometry
  var send: (ElementAction) -> Void = { _ in }
  /// Almost every action also moves Android's one keyboard to that view's display. Only the key
  /// window may do that, or keys typed in another window would land in this app. The argument
  /// says whether a person asked for the action, which may bring the window forward like a click.
  var canAct: (_ asked: Bool) -> Bool = { _ in true }
  var onInputFocusLost: () -> Void = {}
  var post: (Any, NSAccessibility.Notification) -> Void = { element, name in
    NSAccessibility.post(element: element, notification: name)
  }
  private var elements: [Int: AndroidElement] = [:]
  private var rootElements: [AndroidElement] = []
  private(set) var navigation: [Int: GuestAccessibilityNavigation] = [:]

  private(set) var sequence: Int?
  // The window probe’s InputView reads the truncation flag.
  package private(set) var truncated = false
  // The window probe exposes these as AXChildren through InputView.
  package var roots: [NSAccessibilityElement] { rootElements }
  // The window probe’s InputView also asks for the focused element.
  package private(set) var focusedElement: NSAccessibilityElement?

  // The window probe hosts the tree in its own window.
  package init(host: NSView, geometry: @escaping () -> DisplayGeometry) {
    self.host = host
    self.geometry = geometry
  }

  func element(id: Int) -> AndroidElement? { elements[id] }

  // The window probe’s InputView reports focus changes.
  package func inputFocusLost() { onInputFocusLost() }

  // InputAccessibility requires this for the window probe too.
  // Android can send the last snapshot of a turn before its first frame.
  package func pictureChanged() {
    if let host, !rootElements.isEmpty { post(host, .layoutChanged) }
  }

  // The window probe uses InputView’s usual hit testing.
  package func hitTest(_ point: NSPoint) -> NSAccessibilityElement? {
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

  // The window probe applies decoded fixtures without starting a guest watch.
  package func apply(_ snapshot: GuestAccessibilitySnapshot) {
    if let sequence, snapshot.seq <= sequence { return }
    sequence = snapshot.seq
    let previousFocus = focusedElement
    let previousRoots = rootElements.map(\.state.id)
    var changes: [(Any, NSAccessibility.Notification)] = []
    // AppKit must recheck which fields allow a whole-value replacement.
    var layoutChanged = truncated != snapshot.truncated
    truncated = snapshot.truncated
    var next: [Int: AndroidElement] = [:]
    var nextNavigation: [Int: GuestAccessibilityNavigation] = [:]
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
          || old.header != node.header || old.rowHeader != node.rowHeader || old.columnHeader != node.columnHeader
          || (node.header != nil && (old.label != node.label || old.value != node.value))
          || old.actions != node.actions || old.password != node.password
          || old.omittedLinks != node.omittedLinks
          || old.truncated != node.truncated || old.spokenRole != node.spokenRole
          || old.labeledBy != node.labeledBy || (old.fieldError != nil) != (node.fieldError != nil)
          || (old.heading == true) != (node.heading == true)
          || old.paneTitle != node.paneTitle || old.containerTitle != node.containerTitle
          || element.state.parent !== parent
        {
          layoutChanged = true
        }
        let titleChanged = node.role == .heading
          ? (old.value ?? old.label) != (node.value ?? node.label) : old.displayLabel != node.displayLabel
        if titleChanged { changes.append((element, .titleChanged)) }
        if (node.role != .heading && old.value != node.value)
          || old.range != node.range || old.checked != node.checked
          || old.truncated != node.truncated || old.state != node.state
          || old.fieldError != node.fieldError
          || old.expanded != node.expanded || old.isEnabled != node.isEnabled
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
      let previousLinks = element.state.links
      let previousPresentation = element.state.presentation
      element.state.node = node
      let presentation = element.state.presentation
      // An edit outside a link can leave every child and action intact.
      if previousLinks.count != element.state.links.count
        || previousPresentation.menuLinks != presentation.menuLinks
        || previousPresentation.incomplete != presentation.incomplete
        || !previousPresentation.menu.elementsEqual(presentation.menu, by: { $0.action == $1.action })
      {
        layoutChanged = true
      }
      for link in previousLinks where link.target.owner == nil {
        layoutChanged = true
        changes.append((link, .uiElementDestroyed))
      }
      element.state.children = []
      element.state.parent = parent
      if let parent { parent.state.children.append(element) } else { rootElements.append(element) }
      for child in node.children.reversed() { pending.append((child, element)) }
    }

    for root in rootElements {
      var items = GuestAccessibilityNavigation()
      root.state.collectNavigation(into: &items, depth: 0, inWebArea: false)
      if !items.isEmpty { nextNavigation[root.state.id] = items }
    }
    // Refresh search labels even when the targets haven't moved. Comparing
    // the entire index would announce a layout change on a field rename.
    navigation = nextNavigation
    for element in next.values { element.state.updateTable() }
    let removed = elements.values
    elements = next
    // Inactive Android windows can remember their own focused descendants.
    // Only the display's focus id identifies the current input target.
    focusedElement = snapshot.focus.flatMap { next[$0] }
    detach(removed)
    for (element, name) in changes { post(element, name) }
    if let host, layoutChanged || !removed.isEmpty || previousRoots != rootElements.map(\.state.id) {
      post(host, .layoutChanged)
    }
    if focusedElement !== previousFocus, canAct(false),
      let target = focusedElement as AnyObject? ?? host
    {
      post(target, .focusedUIElementChanged)
    }
  }

  private func detach(_ removed: Dictionary<Int, AndroidElement>.Values) {
    let links = removed.flatMap { $0.state.links }
    for element in removed { element.state.detach() }
    for link in links { post(link, .uiElementDestroyed) }
    for element in removed { post(element, .uiElementDestroyed) }
  }

  func clear() {
    sequence = nil
    truncated = false
    let removed = elements.values
    elements = [:]
    navigation = [:]
    rootElements = []
    let hadFocus = focusedElement != nil
    focusedElement = nil
    detach(removed)
    if let host, !removed.isEmpty {
      post(host, .layoutChanged)
      if hadFocus, canAct(false) { post(host, .focusedUIElementChanged) }
    }
  }
}
