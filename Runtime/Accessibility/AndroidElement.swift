import AppKit
import PlayerCore

extension GuestAccessibilityNode.Role {
  var macRole: NSAccessibility.Role {
    switch self {
    case .window, .group, .dialog, .unknown: .group
    case .button: .button
    case .checkbox, .switch: .checkBox
    case .radio, .tab: .radioButton
    case .text: .staticText
    case .heading: .init(rawValue: "AXHeading")
    case .textField: .textField
    case .textArea: .textArea
    case .image: .image
    case .link: .link
    case .slider: .slider
    case .progress: .progressIndicator
    case .popup: .popUpButton
    case .tabs: .tabGroup
    case .list: .list
    case .grid: .table
    case .cell: .cell
    case .scroll: .scrollArea
    case .menu: .menu
    case .menuItem: .menuItem
    case .toolbar: .toolbar
    case .web: .init(rawValue: "AXWebArea")
    }
  }
}

extension GuestAccessibilityAction {
  /// VoiceOver sends these as its cursor moves, without a command from the person.
  var followsCursor: Bool { self == .named("a11yFocus") || self == .named("focus") }
}

/// AppKit imports NSAccessibilityElement callbacks without actor isolation.
/// Keep the mutable state in a separate object owned by the main actor.
@MainActor
final class ElementState {
  let id: Int
  weak var proxy: AndroidElement?
  weak var tree: AccessibilityTree?
  weak var parent: AndroidElement?
  var children: [AndroidElement] = []
  private(set) var presentation = GuestAccessibilityActions()
  private(set) var links: [InlineLink] = []
  private(set) var menuLinks: [InlineLinkTarget] = []
  var node: GuestAccessibilityNode? {
    didSet {
      let next = GuestAccessibilityActions(node)
      if next.links != presentation.links || oldValue?.role != node?.role {
        // Android assigns link action IDs by position. A retained or queued link
        // must never activate the replacement at its old position.
        for link in links { link.target.owner = nil }
        links = next.links.map { InlineLink(owner: self, span: $0) }
      }
      if next.menuLinks != presentation.menuLinks || oldValue?.role != node?.role {
        for target in menuLinks { target.owner = nil }
        menuLinks = next.menuLinks.map { InlineLinkTarget(owner: self, span: $0) }
      }
      presentation = next
    }
  }
  var table: TableLayout?

  init(id: Int, tree: AccessibilityTree) {
    self.id = id
    self.tree = tree
  }

  func detach() {
    tree = nil
    parent = nil
    children = []
    node = nil
    table = nil
  }

  var availableActions: [GuestAccessibilityAction]? {
    guard let node, node.isEnabled, node.role != .window else { return nil }
    return node.actions
  }

  func offers(_ action: GuestAccessibilityAction, link: InlineLinkTarget? = nil) -> Bool {
    guard let tree, let node, let availableActions else { return false }
    if let link { return link.owner === self && link.span.action == action }
    if case .custom = action { return presentation.menu.contains { $0.action == action } }
    return availableActions.contains(action) && node.permits(action, snapshotTruncated: tree.truncated)
  }

  private var containingTable: TableLayout? {
    var ancestor = parent
    while let current = ancestor {
      if let table = current.state.table { return table }
      ancestor = current.state.parent
    }
    return nil
  }

  func headers(on axis: GuestAccessibilityNode.Header) -> [AndroidElement]? {
    if let table { return table.headers(on: axis) }
    guard let node, let header = containingTable?.header(for: node, on: axis) else { return nil }
    return [header]
  }

  var tableContext: String? {
    guard let node, node.rowHeader != nil || node.columnHeader != nil,
      let layout = containingTable, let table = layout.owner?.state.node else { return nil }
    return node.tableContext(
      in: table, rowTitle: layout.header(for: node, on: .row)?.state.node,
      columnTitle: layout.header(for: node, on: .column)?.state.node)
  }

  func updateTable() {
    guard node?.role == .grid || node?.role == .list else {
      table = nil
      return
    }
    if table == nil { table = TableLayout() }
    table?.update(self)
  }

  // The mirror has removed cycles and the snapshot bounds the depth.
  func collectNavigation(
    into items: inout GuestAccessibilityNavigation, depth: Int, inWebArea: Bool
  ) {
    guard let node else { return }
    let web = inWebArea || node.role == .web
    items.append(node, depth: depth, inWebArea: web)
    for child in children {
      child.state.collectNavigation(into: &items, depth: depth + 1, inWebArea: web)
    }
    if !web { items.appendInlineLinks(of: node, links: presentation.links) }
  }
}

// AppKit expects non-Sendable results such as views. Unwrap on the same
// thread before returning to the caller. No work crosses a queue here.
struct CallbackResult<Value>: @unchecked Sendable {
  let value: Value
}

final class AndroidElement: NSAccessibilityElement, NSAccessibilityElementProtocol,
  NSAccessibilityCustomRotorItemSearchDelegate
{
  let state: ElementState

  @MainActor
  init(id: Int, tree: AccessibilityTree) {
    state = ElementState(id: id, tree: tree)
    super.init()
    state.proxy = self
  }

  private func onMain<T>(_ fallback: T, _ read: @MainActor (ElementState) -> T) -> T {
    guard Thread.isMainThread else { return fallback }
    let state = self.state
    return MainActor.assumeIsolated { CallbackResult(value: read(state)) }.value
  }

  private var cached: GuestAccessibilityNode? { onMain(nil) { $0.node } }

  override func isAccessibilityElement() -> Bool { cached != nil }

  // Rotor targets require a nonoptional identifier. Android assigns a
  // unique number for the session, independent of the element's text.
  override func accessibilityIdentifier() -> String { "android-\(state.id)" }

  override func accessibilityParent() -> Any? {
    onMain(nil) { $0.parent as AnyObject? ?? $0.tree?.host }
  }

  override func accessibilityWindow() -> Any? { onMain(nil) { $0.tree?.host?.window } }
  override func accessibilityTopLevelUIElement() -> Any? { accessibilityWindow() }
  override func accessibilityChildren() -> [Any]? {
    onMain(nil) { state in
      var children: [Any] = state.children
      children.append(contentsOf: state.links)
      return children
    }
  }

  override func accessibilitySelectedChildren() -> [Any]? {
    onMain(nil) { state in state.children.filter { $0.state.node?.selected == true } }
  }

  private static let formErrorsLabel = "Form errors"

  override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
    onMain([]) { state in
      guard let owner = state.proxy, let navigation = state.tree?.navigation[state.id] else { return [] }
      var rotors: [NSAccessibilityCustomRotor] = []
      if navigation.hasHeadings {
        rotors.append(NSAccessibilityCustomRotor(rotorType: .heading, itemSearchDelegate: owner))
      }
      if navigation.hasLandmarks {
        rotors.append(NSAccessibilityCustomRotor(rotorType: .landmark, itemSearchDelegate: owner))
      }
      if navigation.hasFormErrors {
        rotors.append(NSAccessibilityCustomRotor(label: Self.formErrorsLabel, itemSearchDelegate: owner))
      }
      if navigation.hasTextFields {
        rotors.append(NSAccessibilityCustomRotor(rotorType: .textField, itemSearchDelegate: owner))
      }
      if navigation.hasLinks {
        rotors.append(NSAccessibilityCustomRotor(rotorType: .link, itemSearchDelegate: owner))
      }
      return rotors
    }
  }

  func rotor(
    _ rotor: NSAccessibilityCustomRotor,
    resultFor parameters: NSAccessibilityCustomRotor.SearchParameters
  ) -> NSAccessibilityCustomRotor.ItemResult? {
    guard Thread.isMainThread else { return nil }
    let kind: GuestAccessibilityNavigation.Kind
    switch rotor.type {
    case .heading: kind = .heading
    case .landmark: kind = .landmark
    case .textField: kind = .textField
    case .link: kind = .link
    case .custom where rotor.label == Self.formErrorsLabel: kind = .formError
    default: return nil
    }
    let previous = parameters.currentItem?.targetElement
    let element = (previous as? AndroidElement)?.state
    let link = (previous as? InlineLink)?.target
    if parameters.currentItem != nil && element == nil && link == nil { return nil }
    let backwards = parameters.searchDirection == .previous
    let filter = parameters.filterString
    return onMain(nil) { state in
      guard let tree = state.tree, let navigation = tree.navigation[state.id] else { return nil }
      var current = element
      var inlineIndex: Int?
      if let link {
        guard let owner = link.owner,
          let index = owner.links.firstIndex(where: { $0.target === link }) else { return nil }
        current = owner
        inlineIndex = index
      }
      if let current, tree.element(id: current.id)?.state !== current { return nil }
      guard let item = navigation.search(
        kind, from: current?.id, inlineIndex: inlineIndex, backwards: backwards, filter: filter),
        let target = tree.element(id: item.id) else { return nil }
      let result: NSAccessibilityCustomRotor.ItemResult
      if let index = item.inlineIndex {
        guard target.state.links.indices.contains(index) else { return nil }
        result = NSAccessibilityCustomRotor.ItemResult(targetElement: target.state.links[index])
      } else {
        result = NSAccessibilityCustomRotor.ItemResult(targetElement: target)
      }
      // Give unnamed fields a role label so AppKit never needs a value as the name.
      if kind == .textField, item.label == nil {
        result.customLabel = target.state.node?.role.macRole.description(with: nil) ?? "Text field"
      } else {
        result.customLabel = item.label
      }
      return result
    }
  }

  override func accessibilityTabs() -> [Any]? {
    onMain(nil) { state in
      guard state.node?.role == .tabs else { return nil }
      return state.children.filter { $0.state.node?.role == .tab }
    }
  }

  override func accessibilityContents() -> [Any]? {
    cached?.role == .scroll ? accessibilityChildren() : nil
  }

  override func accessibilityRole() -> NSAccessibility.Role? { cached?.role.macRole }

  override func accessibilityRoleDescription() -> String? {
    guard let node = cached else { return nil }
    let error = node.spokenError
    let incomplete = node.truncated == true || onMain(false) { $0.presentation.incomplete }
    let context: String? = onMain(nil) { $0.tableContext }
    guard incomplete || error != nil || node.spokenRole != nil || context != nil else {
      return super.accessibilityRoleDescription()
    }
    // AppKit has no public invalid-state property. Keep the error in speech even
    // with hints disabled, without replacing the field's editable value.
    let role = node.spokenRole ?? node.role.macRole.description(with: accessibilitySubrole())
      ?? super.accessibilityRoleDescription()
    var parts: [String] = []
    if incomplete { parts.append("incomplete") }
    if error != nil { parts.append("invalid") }
    if let role { parts.append(role) }
    let description = parts.joined(separator: " ")
    return [description, error, context].compactMap { $0 }.joined(separator: ", ")
  }

  override func accessibilitySubrole() -> NSAccessibility.Subrole? {
    guard let node = cached else { return nil }
    if node.password == true { return .secureTextField }
    switch node.role {
    case .switch: return .init(rawValue: "AXSwitch")
    case .tab: return .init(rawValue: "AXTabButton")
    case .dialog: return .init(rawValue: "AXApplicationDialog")
    default: return nil
    }
  }

  override func accessibilityFrame() -> NSRect {
    onMain(.zero) { state in
      guard let tree = state.tree, let node = state.node else { return .zero }
      return tree.geometry().frame(node.bounds)
    }
  }

  // VoiceOver reads static text as a value. Name containers with AXDescription.
  override func accessibilityLabel() -> String? {
    guard let node = cached, node.role != .text, accessibilityTitle() == nil else { return nil }
    return node.displayLabel
  }

  override func accessibilityTitleUIElement() -> Any? {
    onMain(nil) { state in
      // Resolve just one edge in the current tree. Views can label each other.
      guard let node = state.node, node.password != true,
        let id = node.labeledBy, id != node.id, let title = state.tree?.element(id: id),
        let source = title.state.node, source.password != true
      else { return nil }
      // A header already named in the cell context should not be read twice.
      if (node.rowHeader == id || node.columnHeader == id), state.tableContext != nil,
        state.headers(on: .row)?.first === title || state.headers(on: .column)?.first === title
      {
        return nil
      }
      // Android may have already copied the label's description or text into the field.
      if let label = node.label, label == source.label || label == source.value { return nil }
      return title
    }
  }

  override func accessibilityTitle() -> String? {
    switch cached?.role {
    case .heading: cached?.value ?? cached?.label
    case .button, .checkbox, .switch, .radio, .link, .menuItem, .tab, .popup: cached?.label
    default: nil
    }
  }

  override func accessibilityHelp() -> String? { cached?.accessibilityHelp }

  override func accessibilityPlaceholderValue() -> String? { cached?.hint }
  override func accessibilityValueDescription() -> String? { cached?.state }

  override func accessibilityValue() -> Any? {
    guard let node = cached else { return nil }
    // AXHeading reserves its value for the level, which Android doesn't send.
    if node.role == .heading { return nil }
    if node.role == .popup { return node.value }
    if let checked = node.checked { return checked }
    if let range = node.range { return range.current }
    if node.role == .tab { return node.selected == true ? 1 : 0 }
    if node.role == .text { return node.value ?? node.label }
    return node.value
  }

  override func accessibilityMinValue() -> Any? { cached?.range?.min }
  override func accessibilityMaxValue() -> Any? { cached?.range?.max }
  override func isAccessibilityEnabled() -> Bool { cached?.isEnabled == true }
  override func isAccessibilityFocused() -> Bool {
    onMain(false) { state in
      guard let proxy = state.proxy else { return false }
      return state.tree?.focusedElement === proxy && state.tree?.canAct(false) == true
    }
  }
  override func isAccessibilitySelected() -> Bool { cached?.selected == true }
  override func isAccessibilityExpanded() -> Bool { cached?.expanded == true }

  // Android and AppKit both count text offsets in UTF-16 code units.
  private var textValue: String? { cached?.textValue }

  override func accessibilityNumberOfCharacters() -> Int { textValue?.utf16.count ?? 0 }

  override func accessibilityRange(for index: Int) -> NSRange {
    cached?.characterRange(at: index) ?? NSRange(location: NSNotFound, length: 0)
  }

  // A CRLF forms one Swift Character. Count both code units and include
  // the terminator in the preceding line, even for a final empty line.
  private var lines: [NSRange] {
    guard let text = textValue else { return [] }
    var result: [NSRange] = []
    var start = 0
    var end = 0
    for character in text {
      end += character.utf16.count
      if character.isNewline {
        result.append(NSRange(location: start, length: end - start))
        start = end
      }
    }
    result.append(NSRange(location: start, length: end - start))
    return result
  }

  override func accessibilityLine(for index: Int) -> Int {
    guard index >= 0, index <= accessibilityNumberOfCharacters() else { return NSNotFound }
    return lines.lastIndex { $0.location <= index } ?? NSNotFound
  }

  override func accessibilityRange(forLine line: Int) -> NSRange {
    let ranges = lines
    guard ranges.indices.contains(line) else { return NSRange(location: NSNotFound, length: 0) }
    return ranges[line]
  }

  override func accessibilityInsertionPointLineNumber() -> Int {
    let selection = accessibilitySelectedTextRange()
    guard selection.length == 0 else { return NSNotFound }
    return accessibilityLine(for: selection.location)
  }

  // Android supplies neither the text viewport nor character bounds. AppKit
  // documents no unknown result for either method. Deny both selectors below
  // and return no characters or area if called directly.
  override func accessibilityVisibleCharacterRange() -> NSRange {
    NSRange(location: NSNotFound, length: 0)
  }

  override func accessibilityFrame(for range: NSRange) -> NSRect { .zero }

  override func accessibilitySelectedTextRange() -> NSRange {
    guard let ends = cached?.selection, ends.count == 2,
      let start = ends.min(), let end = ends.max(), start >= 0, end <= accessibilityNumberOfCharacters()
    else { return NSRange(location: NSNotFound, length: 0) }
    return NSRange(location: start, length: end - start)
  }

  override func accessibilitySelectedText() -> String? {
    accessibilityString(for: accessibilitySelectedTextRange())
  }

  override func accessibilityString(for range: NSRange) -> String? {
    guard let value = textValue, valid(range) else { return nil }
    return (value as NSString).substring(with: range)
  }

  override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
    guard let text = accessibilityString(for: range) else { return nil }
    return onMain(nil) { state in
      let result = NSMutableAttributedString(string: text)
      for link in state.links {
        let part = NSIntersectionRange(range, link.target.span.range)
        guard part.length > 0 else { continue }
        // NSAccessibilityLinkTextAttribute refers to the same element as AXChildren.
        result.addAttribute(
          NSAttributedString.Key("AXLink"), value: link,
          range: NSRange(location: part.location - range.location, length: part.length))
      }
      return result
    }
  }

  private func valid(_ range: NSRange) -> Bool {
    let count = accessibilityNumberOfCharacters()
    return range.location >= 0 && range.location <= count && range.length >= 0
      && range.length <= count - range.location
  }

  override func accessibilityRowCount() -> Int {
    onMain(0) { $0.table?.rowCount ?? $0.node?.rows ?? 0 }
  }

  override func accessibilityColumnCount() -> Int {
    onMain(0) { $0.table?.columnCount ?? $0.node?.columns ?? 0 }
  }

  override func accessibilityRowIndexRange() -> NSRange {
    indexRange(cached?.row, span: cached?.rowSpan)
  }

  override func accessibilityColumnIndexRange() -> NSRange {
    indexRange(cached?.column, span: cached?.columnSpan)
  }

  private func indexRange(_ index: Int?, span: Int?) -> NSRange {
    let count = span ?? 1
    guard let index, index >= 0, count > 0, index <= Int.max - count else {
      return NSRange(location: NSNotFound, length: 0)
    }
    return NSRange(location: index, length: count)
  }

  override func accessibilityRowHeaderUIElements() -> [Any]? {
    onMain(nil) { $0.headers(on: .row) }
  }

  override func accessibilityColumnHeaderUIElements() -> [Any]? {
    onMain(nil) { $0.headers(on: .column) }
  }

  override func accessibilityRows() -> [Any]? { onMain(nil) { $0.table?.rows } }
  override func accessibilityColumns() -> [Any]? { onMain(nil) { $0.table?.columns } }

  override func accessibilityVisibleRows() -> [Any]? {
    onMain(nil) { $0.table?.rows?.filter { !$0.accessibilityFrame().isEmpty } }
  }

  override func accessibilityCell(forColumn column: Int, row: Int) -> Any? {
    onMain(nil) { $0.table?.cell(column: column, row: row) }
  }

  private func offers(_ action: GuestAccessibilityAction) -> Bool {
    onMain(false) { $0.offers(action) }
  }

  private func firstAction(_ names: String...) -> GuestAccessibilityAction? {
    names.lazy.map(GuestAccessibilityAction.named).first { self.offers($0) }
  }

  // AppKit has no NSAccessibilityProtocol methods for reveal or page scrolling.
  private var scrollActions: [(NSAccessibility.Action, GuestAccessibilityAction)] {
    var result: [(NSAccessibility.Action, GuestAccessibilityAction)] = []
    func add(_ name: NSAccessibility.Action, _ action: GuestAccessibilityAction?) {
      if let action { result.append((name, action)) }
    }
    add(.init(rawValue: "AXScrollToVisible"), firstAction("a11yFocus"))
    add(.init(rawValue: "AXScrollDownByPage"), firstAction("scrollDown", "scrollForward"))
    add(.init(rawValue: "AXScrollUpByPage"), firstAction("scrollUp", "scrollBackward"))
    add(.init(rawValue: "AXScrollLeftByPage"), firstAction("scrollLeft"))
    add(.init(rawValue: "AXScrollRightByPage"), firstAction("scrollRight"))
    return result
  }

  private var press: GuestAccessibilityAction? {
    cached?.role.isField == true ? firstAction("click", "focus") : firstAction("click")
  }

  private var showMenu: GuestAccessibilityAction? {
    cached?.role == .popup ? firstAction("longClick", "expand", "click") : firstAction("longClick")
  }

  private var focus: GuestAccessibilityAction? { firstAction("focus") }

  @discardableResult
  func perform(
    _ action: GuestAccessibilityAction?, text: String? = nil, selection: [Int]? = nil,
    pressed: Bool = false, link: InlineLinkTarget? = nil
  ) -> Bool {
    guard let action else { return false }
    return onMain(false) { state in
      guard state.offers(action, link: link) else { return false }
      // A field can offer focus as its only way to activate. The AX method
      // tells us whether the person pressed it or VoiceOver moved its cursor.
      guard let tree = state.tree, tree.canAct(pressed || !action.followsCursor) else {
        return false
      }
      tree.send(
        ElementAction(
          element: state, action: action, text: text, selection: selection, pressed: pressed,
          link: link))
      return true
    }
  }

  override func accessibilityPerformPress() -> Bool { perform(press, pressed: true) }
  override func accessibilityPerformShowMenu() -> Bool { perform(showMenu) }
  override func accessibilityPerformIncrement() -> Bool { perform(.named("increment")) }
  override func accessibilityPerformDecrement() -> Bool { perform(.named("decrement")) }

  override func setAccessibilityFocused(_ focused: Bool) {
    if focused { perform(focus) }
  }

  override func setAccessibilitySelected(_ selected: Bool) {
    if selected && cached?.role == .tab && !isAccessibilitySelected() { perform(press) }
  }

  override func setAccessibilityExpanded(_ expanded: Bool) {
    perform(.named(expanded ? "expand" : "collapse"))
  }

  override func setAccessibilityValue(_ value: Any?) {
    if cached?.role.isField == true, let text = value as? String {
      perform(.named("setText"), text: text)
    }
  }

  override func setAccessibilitySelectedTextRange(_ range: NSRange) {
    guard cached?.role.isField == true, valid(range) else { return }
    perform(.named("setSelection"), selection: [range.location, range.location + range.length])
  }

  override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
    switch NSStringFromSelector(selector) {
    case "accessibilityPerformPress": return press != nil
    case "accessibilityPerformShowMenu": return showMenu != nil
    case "accessibilityPerformIncrement": return offers(.named("increment"))
    case "accessibilityPerformDecrement": return offers(.named("decrement"))
    case "setAccessibilityFocused:": return focus != nil
    case "setAccessibilitySelected:": return cached?.role == .tab && press != nil
    case "setAccessibilityExpanded:": return firstAction("expand", "collapse") != nil
    case "setAccessibilityValue:": return offers(.named("setText"))
    case "setAccessibilitySelectedTextRange:":
      return cached?.role.isField == true && offers(.named("setSelection"))
    case "isAccessibilityExpanded": return cached?.expanded != nil
    // A web dialog can be nonmodal. The guest doesn't report modality.
    case "isAccessibilityModal": return false
    case "accessibilityRangeForIndex:": return textValue != nil
    case "accessibilityVisibleCharacterRange", "accessibilityFrameForRange:": return false
    default: return super.isAccessibilitySelectorAllowed(selector)
    }
  }

  // Standard actions use the methods above and their selector checks alone.
  override func accessibilityActionNames() -> [NSAccessibility.Action] {
    scrollActions.map(\.0)
  }

  override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
    perform(scrollActions.first { $0.0 == action }?.1)
  }

  override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    let entries: ([GuestAccessibilityActions.MenuItem], [InlineLinkTarget])? = onMain(nil) { state in
      guard state.availableActions != nil else { return nil }
      return (state.presentation.menu, state.menuLinks)
    }
    guard let (menu, links) = entries else { return nil }
    var actions = menu.map { item in
      NSAccessibilityCustomAction(name: item.name) { [weak self] in
        self?.perform(item.action) ?? false
      }
    }
    for target in links {
      let span = target.span
      actions.append(NSAccessibilityCustomAction(name: span.text) { [weak self] in
        self?.perform(span.action, link: target) ?? false
      })
    }
    return actions
  }
}
