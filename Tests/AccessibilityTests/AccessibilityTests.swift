import AppKit
import PlayerCore
import Testing

@testable import AccessibilityBridge

@MainActor
@Suite("Android accessibility", .timeLimit(.minutes(1)))
struct AccessibilityTests {
  private let host = NSView(frame: .zero)

  private func makeTree() -> AccessibilityTree {
    let tree = AccessibilityTree(host: host) {
      DisplayGeometry(
        video: CGRect(x: 10, y: 30, width: 100, height: 200),
        pixels: CGSize(width: 200, height: 400))
    }
    tree.post = { _, _ in }
    return tree
  }

  private func snapshot(
    _ nodes: String, roots: [Int] = [1], focus: Int? = nil, seq: Int = 1,
    truncated: Bool = false
  ) throws -> GuestAccessibilitySnapshot {
    let json = """
      {"seq":\(seq),"roots":\(roots),"focus":\(focus.map { String($0) } ?? "null"),
       "truncated":\(truncated),"nodes":[\(nodes)]}
      """
    return try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
  }

  @Test func anOmittedRootLeavesOnlyTheHostToReportTruncation() throws {
    let tree = makeTree()
    let nodes = (1...6001).map {
      #"{"id":\#($0),"role":"group","bounds":[0,0,8,8],"children":[]}"#
    }.joined(separator: ",")
    tree.apply(try snapshot(nodes, roots: [6001], focus: 6001))
    #expect(tree.truncated && tree.roots.isEmpty)
    #expect(tree.focusedElement == nil)
    tree.apply(try snapshot("", roots: [], seq: 2))
    #expect(!tree.truncated)
  }

  @Test(arguments: ["textField", "textArea"])
  func protectsPartialValuesWhileKeepingSelection(role: String) throws {
    let tree = makeTree()
    // A four-byte scalar would not fit in the last three bytes of the guest's budget.
    let prefix = String(repeating: "x", count: 4093)
    let field = """
      {"id":1,"role":"\(role)","bounds":[0,0,100,90],"children":[],
       "value":"\(prefix)","selection":[4092,4093],"actions":["setText","setSelection"]}
      """
    let setter = NSSelectorFromString("setAccessibilityValue:")
    var actions: [GuestAccessibilityAction] = []
    tree.send = { actions.append($0.action) }
    tree.apply(try snapshot(field))
    let element = try #require(tree.roots.first as? AndroidElement)
    #expect(element.isAccessibilitySelectorAllowed(setter))
    var layoutChanged = false
    tree.post = { _, name in if name == .layoutChanged { layoutChanged = true } }
    tree.apply(try snapshot(field, seq: 2, truncated: true))
    #expect(layoutChanged)
    #expect(!element.isAccessibilitySelectorAllowed(setter))
    #expect(element.accessibilitySelectedTextRange() == NSRange(location: 4092, length: 1))
    element.setAccessibilityValue(prefix)
    element.setAccessibilitySelectedTextRange(NSRange(location: 4, length: 1))
    #expect(actions == [.named("setSelection")])
    tree.apply(try snapshot(field, seq: 3))
    #expect(tree.roots.first === element)
    #expect(element.isAccessibilitySelectorAllowed(setter))
    element.setAccessibilityValue("new")
    #expect(actions == [.named("setSelection"), .named("setText")])
  }

  @Test func speaksAnErrorAndKeepsTheUnderlyingControl() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],
       "label":"Postal code","value":"123","error":"Too short","help":"Too short. Enter four digits"},
      {"id":2,"role":"switch","bounds":[0,20,80,40],"children":[],"roleDescription":"Changer",
       "actions":["click"],"truncated":true}
      """, roots: [1, 2]))
    let field = try #require(tree.element(id: 1))
    let role = try #require(NSAccessibility.Role.textField.description(with: nil))
    #expect(field.accessibilityRoleDescription() == "invalid " + role + ", Too short")
    #expect(field.accessibilityHelp() == "Too short. Enter four digits")
    #expect(field.accessibilityValue() as? String == "123")
    #expect(field.accessibilityLabel() == "Postal code")
    let toggle = try #require(tree.element(id: 2))
    #expect(toggle.accessibilityRoleDescription() == "incomplete Changer")
    #expect(toggle.accessibilityRole() == .checkBox && toggle.accessibilityPerformPress())
    var changed = false
    tree.post = { _, name in if name == .valueChanged { changed = true } }
    tree.apply(try snapshot("""
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],
       "value":"123","label":"Postal code"}
      """, seq: 2))
    #expect(changed && field.accessibilityHelp() == nil)
    #expect(field.accessibilityRoleDescription()?.contains("Too short") != true)
  }

  @Test func keepsLongErrorsInHelpAndShortensOnlyTheRole() throws {
    let tree = makeTree()
    let prefix = String(repeating: "👋🏽", count: 199)
    tree.apply(try snapshot("""
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],
       "roleDescription":"Code","error":"\(prefix)xy","help":"\(prefix)xy. More"}
      """))
    let field = try #require(tree.element(id: 1))
    #expect(field.accessibilityRoleDescription() == "invalid Code, " + prefix + "…")
    #expect(field.accessibilityHelp() == prefix + "xy. More")
  }

  @Test func resolvesOnlyTheDirectLabelInTheCurrentTree() throws {
    let tree = makeTree()
    let field = """
      {"id":1,"role":"textField","bounds":[0,20,80,40],"children":[],
       "label":"Postal code","labeledBy":2,"value":"123"}
      """
    let label = """
      {"id":2,"role":"text","bounds":[0,0,80,20],"children":[],"value":"Postal code","labeledBy":1}
      """
    tree.apply(try snapshot(field + "," + label, roots: [1, 2]))
    let editor = try #require(tree.element(id: 1))
    let title = try #require(tree.element(id: 2))
    #expect(editor.accessibilityTitleUIElement() == nil)
    #expect(title.accessibilityTitleUIElement() == nil)
    #expect(editor.accessibilityLabel() == "Postal code")
    #expect(editor.accessibilityTitle() == nil && editor.accessibilityHelp() == nil)
    let distinct = label.replacingOccurrences(of: "Postal code", with: "Billing address")
    tree.apply(try snapshot(field + "," + distinct, roots: [1, 2], seq: 2))
    #expect(editor.accessibilityTitleUIElement() as? AndroidElement === title)
    #expect(title.accessibilityTitleUIElement() == nil)
    tree.apply(try snapshot(field, seq: 3))
    #expect(editor.accessibilityTitleUIElement() == nil)
    #expect(editor.accessibilityLabel() == "Postal code")
    #expect(title.accessibilityTitleUIElement() == nil)
    tree.apply(try snapshot(field + "," + """
      {"id":2,"role":"textField","bounds":[0,0,80,20],"children":[],"password":true}
      """, roots: [1, 2], seq: 4))
    #expect(editor.accessibilityTitleUIElement() == nil)
  }

  @Test func inlineLinksUseTheLabRangesAndActivateTheMatchingAction() throws {
    let tree = makeTree()
    let paragraph = """
      {"id":1,"role":"text","bounds":[0,0,80,20],"children":[],
       "value":"📖 Read help or terms",
       "links":[{"start":8,"end":12,"action":1},{"start":16,"end":21,"action":2}],
       "actions":[{"id":1,"label":"help"},{"id":2,"label":"terms"},{"id":42,"label":"Save"}]}
      """
    tree.apply(try snapshot(paragraph))
    let text = try #require(tree.element(id: 1))
    let links = try #require(text.accessibilityChildren() as? [InlineLink])
    try #require(links.count == 2)
    let terms = links[1]
    #expect(terms.accessibilityParent() as? AndroidElement === text)
    #expect(terms.accessibilityRole() == .link && terms.accessibilityTitle() == "terms")
    #expect(!terms.accessibilityFrame().isEmpty && terms.accessibilityFrame() == text.accessibilityFrame())
    let menu = try #require(text.accessibilityCustomActions())
    #expect(menu.map(\.name) == ["Save", "help", "terms"])
    let fallback = try #require(menu.last?.handler)
    let part = try #require(text.accessibilityAttributedString(for: NSRange(location: 10, length: 9)))
    #expect(part.string == "lp or ter")
    let key = NSAttributedString.Key("AXLink")
    #expect(part.attribute(key, at: 0, effectiveRange: nil) as? InlineLink === links[0])
    #expect(part.attribute(key, at: 3, effectiveRange: nil) == nil)
    #expect(part.attribute(key, at: 8, effectiveRange: nil) as? InlineLink === terms)
    var pending: ElementAction?
    tree.send = { pending = $0 }
    tree.canAct = { _ in false }
    #expect(!terms.accessibilityPerformPress() && !fallback())
    tree.canAct = { $0 }
    #expect(fallback())
    let fromMenu = try #require(pending)
    #expect(fromMenu.action == .custom(id: 2, label: "terms"))
    #expect(terms.accessibilityPerformPress())
    let queued = try #require(pending)
    #expect(queued.element === text.state && queued.action == .custom(id: 2, label: "terms"))
    #expect(queued.canSend)
    tree.apply(try snapshot(paragraph, seq: 2))
    #expect(queued.canSend && fromMenu.canSend && text.state.links.last === terms)
    // Android can reuse the action id at a different range with the same label.
    tree.apply(try snapshot(paragraph.replacingOccurrences(of: #""start":16"#, with: #""start":15"#), seq: 3))
    #expect(!terms.isAccessibilityElement() && !terms.accessibilityPerformPress())
    #expect(!queued.canSend && !fromMenu.canSend && !fallback())
    #expect(terms.accessibilityFrame() == .zero)
    let replacement = try #require(text.state.links.last)
    #expect(replacement !== terms)
    tree.clear()
    #expect(replacement.accessibilityTitle() == nil && !replacement.accessibilityPerformPress())
  }

  @Test func wideningPreservesTheActionButDoesNotHideReplacedSpans() throws {
    let tree = makeTree()
    let paragraph = """
      {"id":1,"role":"text","bounds":[0,0,80,20],"children":[],"value":"a👩‍💻b",
       "links":[{"start":1,"end":3,"action":7}],"actions":[{"id":7,"label":"Developer"}]}
      """
    tree.apply(try snapshot(paragraph))
    let owner = try #require(tree.element(id: 1))
    let link = try #require(owner.state.links.first)
    #expect(link.accessibilityTitle() == "👩‍💻")
    let text = try #require(owner.accessibilityAttributedString(for: NSRange(location: 0, length: 7)))
    let key = NSAttributedString.Key("AXLink")
    var effective = NSRange(location: NSNotFound, length: 0)
    let attribute = text.attribute(key, at: 5, effectiveRange: &effective)
    #expect(attribute as? InlineLink === link)
    #expect(effective == NSRange(location: 1, length: 5))
    var pending: ElementAction?
    tree.send = { pending = $0 }
    #expect(link.accessibilityPerformPress())
    let action = try #require(pending)
    #expect(action.action == .custom(id: 7, label: "Developer") && action.canSend)
    let fallback = try #require(owner.accessibilityCustomActions()?.first?.handler)
    let changed = paragraph.replacingOccurrences(of: #""end":3"#, with: #""end":4"#)
    tree.apply(try snapshot(changed, seq: 2))
    #expect(!link.isAccessibilityElement() && !action.canSend && !fallback())
    #expect(owner.state.links.first?.accessibilityTitle() == "👩‍💻")
  }

  @Test func postsLinkRemovalAfterReplacingTheTree() throws {
    let tree = makeTree()
    let paragraph = """
      {"id":1,"role":"text","bounds":[0,0,80,20],"children":[],"value":"Read help",
       "links":[{"start":5,"end":9,"action":1}],"actions":[{"id":1,"label":"help"}]}
      """
    var removed: [InlineLink] = []
    var layoutChanged = false
    tree.post = { [weak tree] element, name in
      if name == .layoutChanged { layoutChanged = true }
      guard name == .uiElementDestroyed, let link = element as? InlineLink else { return }
      #expect(!link.isAccessibilityElement())
      #expect(tree?.element(id: 1)?.state.links.first !== link)
      removed.append(link)
    }
    tree.apply(try snapshot(paragraph))
    let first = try #require(tree.element(id: 1)?.state.links.first)
    layoutChanged = false
    let edited = paragraph.replacingOccurrences(of: "Read", with: "Show")
    tree.apply(try snapshot(edited, seq: 2))
    #expect(removed.isEmpty && !layoutChanged)
    let replaced = edited.replacingOccurrences(of: "Show help", with: "Show more")
    tree.apply(try snapshot(replaced, seq: 3))
    #expect(layoutChanged)
    let second = try #require(tree.element(id: 1)?.state.links.first)
    #expect(removed.count == 1 && removed.first === first)
    tree.apply(try snapshot("", roots: [], seq: 4))
    #expect(removed.count == 2 && removed.last === second)
    tree.apply(try snapshot(paragraph, seq: 5))
    let third = try #require(tree.element(id: 1)?.state.links.first)
    tree.clear()
    #expect(removed.count == 3 && removed.last === third)
  }

  @Test func aWholeTextLinkHasOneNavigationStop() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"link","bounds":[0,0,80,20],"children":[],"label":"Terms","actions":["click"]},
      {"id":2,"role":"link","bounds":[0,20,80,40],"children":[],"value":"Help",
       "links":[{"start":0,"end":4,"action":2}],"actions":["click",{"id":2,"label":"Help"}]}
      """, roots: [1, 2]))
    for id in [1, 2] {
      let link = try #require(tree.element(id: id))
      #expect(link.accessibilityRole() == .link)
      #expect(link.accessibilityChildren()?.isEmpty == true)
      #expect(link.accessibilityPerformPress())
    }
  }

  @Test(arguments: [64, 65, 25_171])
  func capsLinkElementsAndAnnouncesOmissions(count: Int) throws {
    let tree = makeTree()
    let links = (1...count).map { #"{"start":0,"end":1,"action":\#($0)}"# }.joined(separator: ",")
    let actions = (1...count).map { #"{"id":\#($0),"label":"x"}"# }.joined(separator: ",")
    tree.apply(try snapshot("""
      {"id":1,"role":"text","bounds":[0,0,80,20],"children":[],"value":"x",
       "links":[\(links)],"actions":[\(actions)]}
      """))
    let text = try #require(tree.element(id: 1))
    #expect(text.accessibilityChildren()?.count == 64)
    let menu = try #require(text.accessibilityCustomActions())
    #expect(menu.count == 64)
    var action: GuestAccessibilityAction?
    tree.send = { action = $0.action }
    #expect(menu.first?.handler?() == true)
    #expect(action == .custom(id: count == 64 ? 1 : 65, label: "x"))
    let announced = text.accessibilityRoleDescription()?.hasPrefix("incomplete ") == true
    #expect(announced == (count > 64))
    #expect(text.accessibilityValue() as? String == "x")
  }

  @Test func aFloodOfCustomActionsCannotDisplaceStandardCommands() throws {
    let tree = makeTree()
    let apps = (1...200).map { #"{"id":\#($0),"label":"Action \#($0)"}"# }.joined(separator: ",")
    tree.apply(try snapshot("""
      {"id":1,"role":"button","bounds":[0,0,80,20],"children":[],
       "actions":["expand",\(apps),"click","collapse","increment","decrement","scrollUp","dismiss"]}
      """))
    let control = try #require(tree.element(id: 1))
    let menu = try #require(control.accessibilityCustomActions())
    #expect(menu.count == 64)
    #expect(menu.prefix(4).map(\.name) == ["Expand", "Collapse", "Scroll up", "Dismiss"])
    #expect(control.accessibilityRoleDescription()?.hasPrefix("incomplete ") == true)
    #expect(control.accessibilityPerformPress())
    #expect(control.accessibilityPerformIncrement() && control.accessibilityPerformDecrement())
  }

  @Test func windowActionsAreUnavailableAndRevealDoesNotSetInputFocus() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot("""
        {"id":1,"role":"window","bounds":[0,0,200,400],"children":[2,3],
         "actions":["click","focus","a11yFocus","scrollDown",{"id":3,"label":"Pin"}]},
        {"id":2,"role":"textField","bounds":[0,0,20,20],"children":[],"actions":["a11yFocus"]},
        {"id":3,"role":"button","bounds":[0,30,20,50],"children":[],"actions":["a11yFocus","focus"]}
        """))
    let window = try #require(tree.roots.first as? AndroidElement)
    var actions: [GuestAccessibilityAction] = []
    tree.send = { actions.append($0.action) }
    #expect(window.accessibilityActionNames().isEmpty)
    #expect(window.accessibilityCustomActions() == nil)
    #expect(!window.accessibilityPerformPress())
    window.setAccessibilityFocused(true)
    let field = try #require(window.state.children.first)
    field.setAccessibilityFocused(true)
    #expect(actions.isEmpty)
    let reveal = NSAccessibility.Action(rawValue: "AXScrollToVisible")
    #expect(field.accessibilityActionNames() == [reveal])
    field.accessibilityPerformAction(reveal)
    #expect(actions == [.named("a11yFocus")])
    let button = try #require(window.state.children.last)
    button.setAccessibilityFocused(true)
    #expect(actions == [.named("a11yFocus"), .named("focus")])
    #expect(tree.focusedElement == nil)
  }

  @Test func actsOnlyWhereKeysWouldGoAndNeverComesForwardForTheCursor() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot("""
        {"id":1,"role":"textField","bounds":[0,0,20,20],"children":[],
         "actions":["a11yFocus","focus","click","setText",{"id":7,"label":"Pin"}]}
        """))
    let field = try #require(tree.roots.first as? AndroidElement)
    var sent = 0
    var asked: [Bool] = []
    tree.send = { _ in sent += 1 }
    tree.canAct = {
      asked.append($0)
      return false
    }
    field.setAccessibilityFocused(true)
    field.accessibilityPerformAction(.init(rawValue: "AXScrollToVisible"))
    #expect(!field.accessibilityPerformPress())
    field.setAccessibilityValue("a")
    #expect(field.accessibilityCustomActions()?.first?.handler?() == false)
    #expect(sent == 0)
    #expect(asked == [false, false, true, true, true])
    tree.canAct = { _ in true }
    #expect(field.accessibilityPerformPress())
    #expect(sent == 1)
  }

  @Test func cursorFocusNeverClicksButPressCanActivateAField() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot(
        """
        {"id":1,"role":"textField","bounds":[0,0,20,20],"children":[],"actions":["click"]},
        {"id":2,"role":"textArea","bounds":[0,20,20,40],"children":[],"actions":["focus"]}
        """, roots: [1, 2]))
    let click = try #require(tree.roots.first as? AndroidElement)
    let focus = try #require(tree.roots.last as? AndroidElement)
    var requests: [ElementAction] = []
    var asked: [Bool] = []
    tree.send = { requests.append($0) }
    tree.canAct = { bringForward in
      asked.append(bringForward)
      return bringForward
    }
    #expect(!click.isAccessibilitySelectorAllowed(NSSelectorFromString("setAccessibilityFocused:")))
    click.setAccessibilityFocused(true)
    focus.setAccessibilityFocused(true)
    #expect(asked == [false])
    #expect(requests.isEmpty)

    #expect(click.accessibilityPerformPress())
    #expect(focus.accessibilityPerformPress())
    #expect(asked == [false, true, true])
    #expect(requests.map(\.action) == [.named("click"), .named("focus")])
    #expect(requests.map(\.pressed) == [true, true])
    tree.canAct = { _ in true }
    click.setAccessibilityFocused(true)
    focus.setAccessibilityFocused(true)
    #expect(requests.count == 3)
    #expect(requests.last?.pressed == false)
  }

  @Test func keepsIdentityAndPostsOnlyAfterTheSnapshotChanges() throws {
    let tree = makeTree()
    var posts: [NSAccessibility.Notification] = []
    tree.post = { _, name in posts.append(name) }
    let field = """
      {"id":1,"role":"textField","bounds":[0,0,100,90],"children":[],
       "label":"Query","value":"a","selection":[0,1],"actions":["setText","setSelection"]}
      """
    tree.apply(try snapshot(field))
    let element = try #require(tree.roots.first as? AndroidElement)
    let rotor = try #require(element.accessibilityCustomRotors().first)
    #expect(rotor.type == .textField)
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .next
    search.filterString = "Query"
    #expect(element.rotor(rotor, resultFor: search)?.targetElement === element)
    posts = []
    var requests: [ElementAction] = []
    tree.send = { requests.append($0) }
    element.setAccessibilityValue("📖")
    element.setAccessibilitySelectedTextRange(NSRange(location: 1, length: 0))
    try #require(requests.count == 2)
    #expect(requests[0].action == .named("setText"))
    #expect(requests[0].text?.utf16.count == 2)
    #expect(requests[1].action == .named("setSelection"))
    #expect(requests[1].selection == [1, 1])
    #expect(posts.isEmpty)
    #expect(element.accessibilityNumberOfCharacters() == 1)
    let changed = """
      {"id":1,"role":"textField","bounds":[0,0,100,90],"children":[],
       "label":"Search","value":"📖","selection":[2,0],"actions":["setText","setSelection"]}
      """
    tree.apply(try snapshot(changed, focus: 1, seq: 2))
    #expect(tree.roots.first === element)
    #expect(tree.focusedElement === element)
    #expect(element.isAccessibilityFocused())
    #expect(element.accessibilitySelectedTextRange() == NSRange(location: 0, length: 2))
    #expect(element.accessibilitySelectedText()?.utf16.count == 2)
    #expect(posts.contains(.selectedTextChanged))
    #expect(posts.contains(.valueChanged))
    #expect(posts.contains(.titleChanged))
    #expect(posts.contains(.focusedUIElementChanged))
    #expect(!posts.contains(.layoutChanged))
    #expect(element.rotor(rotor, resultFor: search) == nil)
    search.filterString = "Search"
    let renamed = try #require(element.rotor(rotor, resultFor: search))
    #expect(renamed.targetElement === element)
    #expect(renamed.customLabel == "Search")
    posts = []
    tree.apply(try snapshot(field))
    tree.apply(try snapshot(changed, focus: 1, seq: 3))
    #expect(posts.isEmpty)

    let typed = """
      {"id":1,"role":"textField","bounds":[0,0,100,90],"children":[],"links":[],
       "label":"Search","value":"📖a","selection":[3,3],"actions":["setText","setSelection"]}
      """
    tree.apply(try snapshot(typed, focus: 1, seq: 4))
    #expect(posts == [.valueChanged, .selectedTextChanged])
    posts = []
    let relabeled = typed.replacingOccurrences(of: "Search", with: "Find")
    tree.apply(try snapshot(relabeled, focus: 1, seq: 5))
    #expect(posts == [.titleChanged])
    search.filterString = "Find"
    #expect(element.rotor(rotor, resultFor: search)?.targetElement === element)
    posts = []
    tree.apply(try snapshot("", roots: [], seq: 6))
    #expect(posts.contains(.uiElementDestroyed))
    #expect(posts.contains(.layoutChanged))
    #expect(tree.focusedElement == nil)
    #expect(element.accessibilityValue() == nil)
    #expect(!element.isAccessibilityElement())
    element.setAccessibilityValue("b")
    #expect(requests.count == 2)
  }

  @Test func aBackgroundWindowDoesNotClaimTheKeyboardOrAnnounceFocus() throws {
    let tree = makeTree()
    var notifications: [NSAccessibility.Notification] = []
    tree.post = { _, name in notifications.append(name) }
    var isKey = false
    tree.canAct = { _ in isKey }
    let fields = """
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],"focused":true},
      {"id":2,"role":"textField","bounds":[0,20,80,40],"children":[],"focused":true}
      """
    tree.apply(try snapshot(fields, roots: [1, 2], focus: 2))
    let remembered = try #require(tree.roots.first as? AndroidElement)
    let current = try #require(tree.roots.last as? AndroidElement)
    #expect(!current.isAccessibilityFocused())
    isKey = true
    #expect(!remembered.isAccessibilityFocused())
    #expect(current.isAccessibilityFocused())
    isKey = false
    tree.clear()
    #expect(!notifications.contains(.focusedUIElementChanged))
  }

  @Test func mapsFrontWindowAndSkipsMissingOrCyclicChildren() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot(
        """
        {"id":1,"role":"dialog","bounds":[10,0,180,260],"children":[2,3,99],"label":"Edit"},
        {"id":2,"role":"button","bounds":[20,20,100,60],"children":[1]},
        {"id":3,"role":"text","bounds":[10,100,160,140],"children":[],"label":"Note"},
        {"id":4,"role":"window","bounds":[0,0,200,400],"children":[5]},
        {"id":5,"role":"textField","bounds":[0,0,20,20],"children":[],"focused":true}
        """, roots: [1, 4]))
    #expect(tree.focusedElement == nil)
    let dialog = try #require(tree.roots.first as? AndroidElement)
    #expect(dialog.accessibilityTitle() == nil)
    #expect(dialog.accessibilityLabel() != nil)
    try #require(dialog.state.children.count == 2)
    let button = dialog.state.children[0]
    #expect(button.state.children.isEmpty)
    #expect(button.accessibilityParent() as? AndroidElement === dialog)
    #expect(button.accessibilityFrame() == CGRect(x: 20, y: 200, width: 40, height: 20))
    #expect(tree.hitTest(CGPoint(x: 30, y: 204)) === button)
    #expect(tree.hitTest(CGPoint(x: 17, y: 204)) === dialog)
    #expect(tree.hitTest(CGPoint(x: 17, y: 40)) === tree.roots.last)
    #expect(tree.hitTest(CGPoint(x: 17, y: 15)) == nil)
    let text = dialog.state.children[1]
    #expect(text.accessibilityValue() != nil)
    #expect(text.accessibilityLabel() == nil)
  }

  @Test func readsCurrentScreenGeometryWithoutAnotherSnapshot() throws {
    final class Video {
      var rect = CGRect(x: -100, y: 20, width: 100, height: 200)
    }
    let video = Video()
    let tree = AccessibilityTree(host: host) {
      DisplayGeometry(video: video.rect, pixels: CGSize(width: 100, height: 200))
    }
    tree.post = { _, _ in }
    tree.apply(try snapshot(#"{"id":1,"role":"image","bounds":[-10,10,50,40],"children":[]}"#))
    let image = try #require(tree.roots.first)
    #expect(image.accessibilityFrame() == CGRect(x: -100, y: 180, width: 50, height: 30))
    video.rect = CGRect(x: 100, y: 0, width: 200, height: 400)
    #expect(image.accessibilityFrame() == CGRect(x: 100, y: 320, width: 100, height: 60))
    video.rect = .zero
    #expect(image.accessibilityFrame() == .zero)
  }

  @Test func mapsRotatedBoundsOnceWhenTheFirstLandscapeFrameArrives() throws {
    final class Video {
      var geometry = DisplayGeometry(
        video: CGRect(x: 80, y: 10, width: 300, height: 600),
        pixels: CGSize(width: 600, height: 1200))
    }
    let video = Video()
    let tree = AccessibilityTree(host: host) { video.geometry }
    tree.post = { _, _ in }
    tree.apply(try snapshot(#"{"id":1,"role":"button","bounds":[20,50,120,150],"children":[]}"#))
    let button = try #require(tree.roots.first)
    #expect(button.accessibilityFrame() == CGRect(x: 90, y: 535, width: 50, height: 50))

    // The old portrait picture stays until a landscape frame arrives. Its
    // mode no longer matches the bounds in Android's new snapshot.
    let json = #"{"id":7,"port":1,"width":1200,"height":600,"rotation":0,"density":320}"#
    video.geometry.panel = try JSONDecoder().decode(GuestDisplayState.self, from: Data(json.utf8))
    tree.apply(
      try snapshot(
        #"{"id":1,"role":"button","bounds":[1050,20,1150,120],"children":[]}"#, seq: 2))
    #expect(button.accessibilityFrame() == .zero)
    #expect(tree.hitTest(CGPoint(x: 590, y: 300)) == nil)

    var updated: CGRect?
    tree.post = { _, name in
      if name == .layoutChanged { updated = button.accessibilityFrame() }
    }
    video.geometry = DisplayGeometry(
      video: CGRect(x: 40, y: 60, width: 600, height: 300),
      pixels: CGSize(width: 1200, height: 600), panel: video.geometry.panel)
    tree.pictureChanged()
    #expect(updated == CGRect(x: 565, y: 300, width: 50, height: 50))
    #expect(button.accessibilityFrame() == CGRect(x: 565, y: 300, width: 50, height: 50))
    #expect(tree.hitTest(CGPoint(x: 590, y: 325)) === button)
    #expect(tree.hitTest(CGPoint(x: 590, y: 370)) == nil)
  }

  @Test func hitTestsFollowThePanelThroughQuarterAndHalfTurns() throws {
    let bounds = #"{"id":1,"role":"button","bounds":[10,20,30,60],"children":[]}"#
    for (degrees, width, height, frame) in [
      (90, 100, 200, CGRect(x: -80, y: 115, width: 20, height: 10)),
      (180, 200, 100, CGRect(x: -15, y: 40, width: 10, height: 20)),
      (270, 100, 200, CGRect(x: -90, y: 35, width: 20, height: 10)),
    ] {
      let json = """
        {"id":7,"port":1,"width":\(width),"height":\(height),"rotation":\(degrees),"density":320}
        """
      let panel = try JSONDecoder().decode(GuestDisplayState.self, from: Data(json.utf8))
      let video = CGRect(x: -100, y: 30, width: CGFloat(width) / 2, height: CGFloat(height) / 2)
      let tree = AccessibilityTree(host: host) {
        DisplayGeometry(video: video, pixels: CGSize(width: width, height: height), panel: panel)
      }
      tree.post = { _, _ in }
      tree.apply(try snapshot(bounds))
      let button = try #require(tree.roots.first)
      #expect(button.accessibilityFrame() == frame)
      #expect(tree.hitTest(CGPoint(x: frame.midX, y: frame.midY)) === button)
      #expect(tree.hitTest(CGPoint(x: video.minX - 1, y: frame.midY)) == nil)
    }
  }

  @Test func respectsMaskedValuesSeparateLabelsAndOmittedRanges() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot("""
        {"id":1,"role":"window","bounds":[0,0,200,400],"children":[2,3,4,5]},
        {"id":2,"role":"text","bounds":[0,0,40,20],"children":[],"value":"Name"},
        {"id":3,"role":"textField","bounds":[0,20,40,40],"children":[],"password":true,
         "value":"••","selection":[0,2],"hint":"Enter text"},
        {"id":4,"role":"progress","bounds":[0,40,40,60],"children":[]},
        {"id":5,"role":"checkbox","bounds":[0,60,40,80],"children":[],"checked":1}
        """))
    let window = try #require(tree.roots.first as? AndroidElement)
    let items = window.state.children
    try #require(items.count == 4)
    #expect(items[0].accessibilityRole() == .staticText)
    let field = items[1]
    #expect(field.accessibilitySubrole() == .secureTextField)
    #expect(field.accessibilityLabel() == nil)
    #expect(field.accessibilityPlaceholderValue() != nil)
    #expect(field.accessibilityNumberOfCharacters() == 2)
    guard field.accessibilityValue() as? String == "••", field.accessibilitySelectedText() == "••"
    else {
      Issue.record("The secure field lost its masking.")
      return
    }
    #expect(items[2].accessibilityMinValue() == nil)
    #expect(items[2].accessibilityMaxValue() == nil)
    #expect(items[2].accessibilityValue() == nil)
    #expect(items[3].accessibilityRole() == .checkBox)
    #expect(items[3].accessibilitySubrole() == nil)
    #expect(items[3].accessibilityValue() as? Int == 1)
  }

  @Test func announcesHeadingTextAsTheTitleWithoutALevel() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"heading","bounds":[0,0,80,20],"children":[],"value":"Inbox","label":"Mail"}
      """))
    let heading = try #require(tree.roots.first as? AndroidElement)
    #expect(heading.accessibilityRole()?.rawValue == "AXHeading")
    #expect(heading.accessibilityTitle() == "Inbox")
    #expect(heading.accessibilityLabel() == nil)
    #expect(heading.accessibilityValue() == nil)

    var posts: [NSAccessibility.Notification] = []
    tree.post = { _, name in posts.append(name) }
    tree.apply(try snapshot("""
      {"id":1,"role":"heading","bounds":[0,0,80,20],"children":[],"label":"Mail"}
      """, seq: 2))
    #expect(heading.accessibilityTitle() == "Mail")
    #expect(posts == [.titleChanged])
  }

  @Test func reportsTableHeadersAndRefreshesCellSpeechWithoutChangingItsValue() throws {
    let tree = makeTree()
    let grid = """
      {"id":1,"role":"grid","bounds":[0,0,200,400],"children":[2,3,4],"rows":12,"columns":4},
      {"id":2,"role":"group","bounds":[0,30,160,60],"children":[5]},
      {"id":3,"role":"heading","bounds":[0,30,60,60],"children":[],"header":"row","value":"March",
       "row":2,"column":0},
      {"id":4,"role":"cell","bounds":[60,0,160,30],"children":[],"header":"column","label":"Revenue",
       "row":0,"column":1},
      {"id":5,"role":"cell","bounds":[60,30,160,60],"children":[],"row":2,"column":1,
       "label":"42","labeledBy":3,"rowHeader":3,"columnHeader":4}
      """
    tree.apply(try snapshot(grid))
    let table = try #require(tree.element(id: 1))
    let row = try #require(tree.element(id: 3))
    let column = try #require(tree.element(id: 4))
    let cell = try #require(table.accessibilityCell(forColumn: 1, row: 2) as? AndroidElement)
    for element in [table, cell] {
      #expect(element.accessibilityRowHeaderUIElements() as? [AndroidElement] == [row])
      #expect(element.accessibilityColumnHeaderUIElements() as? [AndroidElement] == [column])
    }
    #expect(cell.accessibilityRoleDescription()?.hasSuffix("March, Revenue, row 3 of 12, column 2 of 4") == true)
    #expect(cell.accessibilityLabel() == "42" && cell.accessibilityValue() == nil)
    #expect(cell.accessibilityTitleUIElement() == nil)
    #expect(row.accessibilityTitle() == "March")
    var layoutChanged = false
    tree.post = { _, name in if name == .layoutChanged { layoutChanged = true } }
    tree.apply(try snapshot(grid.replacingOccurrences(of: "March", with: "April"), seq: 2))
    #expect(layoutChanged)
    #expect(cell.accessibilityRoleDescription()?.contains("April, Revenue") == true)
    tree.apply(try snapshot(grid.replacingOccurrences(of: "[2,3,4]", with: "[2,4]"), seq: 3))
    #expect(table.accessibilityRowHeaderUIElements() == nil)
    #expect(cell.accessibilityRowHeaderUIElements() == nil)
    #expect(cell.accessibilityRoleDescription()?.contains("April") == false)
    tree.clear()
    #expect(cell.accessibilityColumnHeaderUIElements() == nil)
  }

  @Test func refusesHeadersFromOtherTablesAndKeepsLegacyCellsUnchanged() throws {
    let tree = makeTree()
    let grid = """
      {"id":1,"role":"grid","bounds":[0,0,200,400],"children":[2,3,4]},
      {"id":2,"role":"cell","bounds":[0,0,80,30],"children":[],"row":0,"column":0,"label":"First"},
      {"id":3,"role":"grid","bounds":[0,30,80,60],"children":[5]},
      {"id":4,"role":"cell","bounds":[0,60,80,90],"children":[],"row":1,"column":1,
       "rowHeader":5,"columnHeader":2,"label":"42"},
      {"id":5,"role":"cell","bounds":[0,30,80,60],"children":[],"header":"row","label":"Nested"}
      """
    tree.apply(try snapshot(grid))
    let table = try #require(tree.element(id: 1))
    let cell = try #require(tree.element(id: 4))
    let legacy = try #require(tree.element(id: 2))
    #expect(table.accessibilityRowHeaderUIElements() == nil)
    #expect(table.accessibilityColumnHeaderUIElements() == nil)
    #expect(cell.accessibilityRowHeaderUIElements() == nil)
    #expect(cell.accessibilityColumnHeaderUIElements() == nil)
    #expect(cell.accessibilityRoleDescription() == legacy.accessibilityRoleDescription())
    #expect(legacy.accessibilityLabel() == "First")
    #expect(tree.element(id: 3)?.accessibilityRowHeaderUIElements()?.count == 1)
  }

  @Test func exposesSparseRowsAndColumnsWithoutBorrowingNestedItems() throws {
    let tree = makeTree()
    let nodes = """
      {"id":1,"role":"grid","bounds":[0,0,200,400],"children":[2,3,4,5],"rows":100,"columns":4},
      {"id":2,"role":"cell","bounds":[80,0,100,20],"children":[],"row":7,"column":2},
      {"id":3,"role":"cell","bounds":[0,0,80,20],"children":[],"row":7,"column":0,"columnSpan":2},
      {"id":4,"role":"cell","bounds":[0,400,80,420],"children":[],"row":9,"column":0},
      {"id":5,"role":"list","bounds":[0,20,80,40],"children":[6]},
      {"id":6,"role":"text","bounds":[0,20,80,40],"children":[],"row":0,"value":"First"}
      """
    tree.apply(try snapshot(nodes))
    let grid = try #require(tree.roots.first as? AndroidElement)
    let rows = try #require(grid.accessibilityRows() as? [NSAccessibilityElement])
    let columns = try #require(grid.accessibilityColumns() as? [NSAccessibilityElement])
    #expect(rows.map { $0.accessibilityIndex() } == [7, 9])
    #expect(columns.map { $0.accessibilityIndex() } == [0, 1, 2])
    #expect(grid.accessibilityRowCount() == 100)
    #expect(grid.accessibilityColumnCount() == 4)
    let row = try #require(rows.first)
    #expect(row.accessibilityRole() == .row)
    #expect(row.accessibilityParent() as? AndroidElement === grid)
    #expect(row.accessibilityFrame() == CGRect(x: 10, y: 220, width: 50, height: 10))
    #expect(grid.accessibilityVisibleRows() as? [NSAccessibilityElement] == [row])
    let cells = try #require(row.accessibilityChildren() as? [AndroidElement])
    #expect(cells.map { $0.state.id } == [3, 2])
    #expect(columns.first?.accessibilityRole() == .column)
    #expect(columns.first?.accessibilityChildren()?.count == 2)
    #expect(grid.accessibilityCell(forColumn: 1, row: 7) as? AndroidElement === cells.first)
    #expect(grid.accessibilityCell(forColumn: 0, row: 0) == nil)
    let list = try #require(grid.state.children.last)
    #expect(list.accessibilityRowCount() == 1)
    #expect(list.accessibilityColumnCount() == 0)
    let listRow = try #require(list.accessibilityRows()?.first as? NSAccessibilityElement)
    #expect(listRow.accessibilityChildren()?.first as? AndroidElement === list.state.children.first)
    #expect(list.accessibilityColumns()?.isEmpty == true)
    #expect(list.accessibilityCell(forColumn: 0, row: 0) == nil)

    tree.apply(try snapshot(nodes, seq: 2))
    #expect(grid.accessibilityRows()?.first as? NSAccessibilityElement === row)
    tree.clear()
    #expect(!row.isAccessibilityElement())
    #expect(row.accessibilityChildren()?.isEmpty == true)
    #expect(row.accessibilityParent() == nil)
  }

  @Test func readsWholeCharactersFromAnyUTF16IndexInTheCurrentText() throws {
    let tree = makeTree()
    let selector = NSSelectorFromString("accessibilityRangeForIndex:")
    tree.apply(try snapshot("""
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],"value":"x👩🏽‍💻e\u{301}"},
      {"id":2,"role":"button","bounds":[0,20,80,40],"children":[],"label":"Save"}
      """, roots: [1, 2]))
    let field = try #require(tree.element(id: 1))
    let button = try #require(tree.element(id: 2))
    #expect(field.isAccessibilitySelectorAllowed(selector))
    #expect(!button.isAccessibilitySelectorAllowed(selector))
    let missing = NSRange(location: NSNotFound, length: 0)
    #expect(button.accessibilityRange(for: 0) == missing)
    for index in 1...7 {
      let range = field.accessibilityRange(for: index)
      #expect(range == NSRange(location: 1, length: 7))
      #expect(field.accessibilityString(for: range) == "👩🏽‍💻")
    }
    #expect(field.accessibilityRange(for: 9) == NSRange(location: 8, length: 2))
    #expect(field.accessibilityRange(for: 10) == missing)
    #expect(field.accessibilityRange(for: -1) == missing)
    tree.apply(try snapshot("""
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],"value":"ab"}
      """, seq: 2))
    #expect(field.accessibilityRange(for: 1) == NSRange(location: 1, length: 1))
    tree.clear()
    #expect(field.accessibilityRange(for: 0) == missing)
    #expect(!field.isAccessibilitySelectorAllowed(selector))
  }

  @Test func countsExplicitLineBreaksAndCaretPositionsInUTF16() throws {
    let tree = makeTree()
    tree.apply(try snapshot(#"""
      {"id":1,"role":"textArea","bounds":[0,0,80,40],"children":[],
       "value":"📖\r\n\nab\n","selection":[5,5]}
      """#))
    let text = try #require(tree.roots.first as? AndroidElement)
    #expect(text.accessibilityNumberOfCharacters() == 8)
    #expect(text.accessibilityLine(for: 1) == 0)
    #expect(text.accessibilityLine(for: 3) == 0)
    #expect(text.accessibilityLine(for: 4) == 1)
    #expect(text.accessibilityInsertionPointLineNumber() == 2)
    #expect(text.accessibilityLine(for: 8) == 3)
    #expect(text.accessibilityRange(forLine: 0) == NSRange(location: 0, length: 4))
    #expect(text.accessibilityRange(forLine: 1) == NSRange(location: 4, length: 1))
    #expect(text.accessibilityRange(forLine: 3) == NSRange(location: 8, length: 0))
    let line = text.accessibilityRange(forLine: 2)
    #expect(text.accessibilityString(for: line) == "ab\n")
    #expect(text.accessibilityLine(for: -1) == NSNotFound)
    #expect(text.accessibilityLine(for: 9) == NSNotFound)
    #expect(text.accessibilityRange(forLine: 4).location == NSNotFound)
    #expect(text.accessibilityRange(forLine: -1).location == NSNotFound)
  }

  @Test func readsOnlySuppliedStaticTextAndHandlesEmptyFields() throws {
    let tree = makeTree()
    tree.apply(try snapshot(#"""
      {"id":1,"role":"text","bounds":[0,0,80,40],"children":[],"label":"One\nTwo"},
      {"id":2,"role":"textField","bounds":[0,40,80,60],"children":[],"hint":"Name","selection":[0,0]}
      """#, roots: [1, 2]))
    let text = try #require(tree.roots.first as? AndroidElement)
    #expect(text.accessibilityString(for: text.accessibilityRange(forLine: 1)) == "Two")
    #expect(text.accessibilityInsertionPointLineNumber() == NSNotFound)
    let field = try #require(tree.roots.last as? AndroidElement)
    #expect(field.accessibilityInsertionPointLineNumber() == 0)
    #expect(field.accessibilityRange(forLine: 0) == NSRange(location: 0, length: 0))
    #expect(field.accessibilityVisibleCharacterRange().length == 0)
    tree.clear()
    #expect(text.accessibilityLine(for: 0) == NSNotFound)
    #expect(text.accessibilityVisibleCharacterRange().location == NSNotFound)
  }

  @Test func exposesOnlyTheContentsAndStateOfEachRole() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"dialog","bounds":[0,0,200,400],"children":[2]},
      {"id":2,"role":"scroll","bounds":[0,0,200,400],"children":[3,6,7]},
      {"id":3,"role":"tabs","bounds":[0,0,100,20],"children":[4,5]},
      {"id":4,"role":"tab","bounds":[0,0,40,20],"children":[],"label":"Home","selected":true},
      {"id":5,"role":"group","bounds":[40,0,100,20],"children":[]},
      {"id":6,"role":"popup","bounds":[0,20,100,40],"children":[],"label":"English"},
      {"id":7,"role":"popup","bounds":[0,40,100,60],"children":[],"label":"Size","value":"Large"}
      """))
    let dialog = try #require(tree.roots.first as? AndroidElement)
    let modal = NSSelectorFromString("isAccessibilityModal")
    #expect(dialog.accessibilitySubrole()?.rawValue == "AXApplicationDialog")
    #expect(!dialog.isAccessibilityModal())
    #expect(!dialog.isAccessibilitySelectorAllowed(modal))
    #expect(dialog.accessibilityContents() == nil)
    let scroll = try #require(dialog.state.children.first)
    #expect(!scroll.isAccessibilitySelectorAllowed(modal))
    #expect(scroll.accessibilityTabs() == nil)
    let contents = try #require(scroll.accessibilityContents() as? [AndroidElement])
    #expect(contents == scroll.state.children)
    try #require(contents.count == 3)
    let tabs = contents[0]
    #expect(tabs.accessibilityTabs()?.count == 1)
    #expect(tabs.accessibilityTabs()?.first as? AndroidElement === tabs.state.children.first)
    #expect(contents[1].accessibilityTitle() == "English")
    #expect(contents[1].accessibilityLabel() == nil)
    #expect(contents[1].accessibilityValue() == nil)
    #expect(contents[2].accessibilityTitle() == "Size")
    #expect(contents[2].accessibilityValue() as? String == "Large")
    tree.clear()
    #expect(!dialog.isAccessibilitySelectorAllowed(modal))
    #expect(scroll.accessibilityContents() == nil)
    #expect(tabs.accessibilityTabs() == nil)
  }

  @Test func omitsUnknownTextGeometryWhileKeepingTheControlFrame() throws {
    let tree = makeTree()
    tree.apply(try snapshot(#"""
      {"id":1,"role":"textArea","bounds":[0,0,80,20],"children":[],
       "value":"One\nTwo\nThree\nFour","selection":[8,8],"actions":["scrollUp","scrollDown"]}
      """#))
    let text = try #require(tree.roots.first as? AndroidElement)
    for name in ["accessibilityVisibleCharacterRange", "accessibilityFrameForRange:"] {
      #expect(!text.isAccessibilitySelectorAllowed(NSSelectorFromString(name)))
    }
    #expect(text.accessibilityVisibleCharacterRange() == NSRange(location: NSNotFound, length: 0))
    #expect(text.accessibilityFrame(for: NSRange(location: 8, length: 5)) == .zero)
    #expect(text.accessibilityFrame(for: NSRange(location: 1, length: Int.max)) == .zero)
    #expect(!text.accessibilityFrame().isEmpty)
    #expect(text.accessibilityInsertionPointLineNumber() == 2)
  }

  @Test func retainedAxesCannotFollowAReplacementCell() throws {
    let tree = makeTree()
    func nodes(_ id: Int) -> String {
      """
      {"id":1,"role":"grid","bounds":[0,0,200,400],"children":[\(id),4],"rows":9,"columns":2},
      {"id":\(id),"role":"cell","bounds":[0,0,80,20],"children":[],"row":7,"column":0},
      {"id":4,"role":"cell","bounds":[80,20,160,40],"children":[],"row":8,"column":1}
      """
    }
    tree.apply(try snapshot(nodes(2)))
    let grid = try #require(tree.roots.first as? AndroidElement)
    let row = try #require(grid.accessibilityRows()?.first as? NSAccessibilityElement)
    let column = try #require(grid.accessibilityColumns()?.first as? NSAccessibilityElement)
    let otherRow = try #require(grid.accessibilityRows()?.last as? NSAccessibilityElement)
    tree.apply(try snapshot(nodes(3), seq: 2))
    for old in [row, column] {
      #expect(!old.isAccessibilityElement())
      #expect(old.accessibilityParent() == nil)
      #expect(old.accessibilityChildren()?.isEmpty == true)
      #expect(old.accessibilityFrame().isEmpty)
    }
    #expect(grid.accessibilityRows()?.last as? NSAccessibilityElement === otherRow)
    let newRow = try #require(grid.accessibilityRows()?.first as? NSAccessibilityElement)
    let newColumn = try #require(grid.accessibilityColumns()?.first as? NSAccessibilityElement)
    #expect(newRow !== row)
    #expect(newColumn !== column)
    for axis in [newRow, newColumn] {
      let cell = try #require(axis.accessibilityChildren()?.first as? AndroidElement)
      #expect(cell.state.id == 3)
    }
  }

  @Test func coversEveryPositionOfASpanningCellWithoutFillingGaps() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"grid","bounds":[0,0,100,80],"children":[2]},
      {"id":2,"role":"cell","bounds":[0,0,80,40],"children":[],
       "row":7,"rowSpan":2,"column":2,"columnSpan":2}
      """))
    let grid = try #require(tree.roots.first as? AndroidElement)
    let cell = try #require(grid.state.children.first)
    let rows = try #require(grid.accessibilityRows() as? [NSAccessibilityElement])
    let columns = try #require(grid.accessibilityColumns() as? [NSAccessibilityElement])
    #expect(grid.accessibilityRowCount() == 9)
    #expect(grid.accessibilityColumnCount() == 4)
    #expect(rows.map { $0.accessibilityIndex() } == [7, 8])
    #expect(columns.map { $0.accessibilityIndex() } == [2, 3])
    #expect(grid.accessibilityVisibleRows()?.count == 2)
    for axis in rows + columns {
      #expect(axis.accessibilityChildren() as? [AndroidElement] == [cell])
    }
    for row in 7...8 {
      for column in 2...3 {
        #expect(grid.accessibilityCell(forColumn: column, row: row) as? AndroidElement === cell)
      }
    }
    #expect(grid.accessibilityCell(forColumn: 2, row: 6) == nil)
    #expect(grid.accessibilityCell(forColumn: 4, row: 7) == nil)
  }

  @Test(arguments: [(0, 6000), (50_000, 1)])
  func createsOnlyRequestedTableAxes(start: Int, count: Int) throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"grid","bounds":[0,0,100,80],"children":[2]},
      {"id":2,"role":"cell","bounds":[0,0,80,40],"children":[],
       "row":\(start),"rowSpan":\(count),"column":\(start),"columnSpan":\(count)}
      """))
    let grid = try #require(tree.roots.first as? AndroidElement)
    let layout = try #require(grid.state.table)
    let cell = try #require(grid.state.children.first)
    let last = start + count - 1
    #expect(grid.accessibilityRowCount() == last + 1)
    #expect(grid.accessibilityColumnCount() == last + 1)
    #expect(grid.accessibilityCell(forColumn: last, row: last) as? AndroidElement === cell)
    #expect(layout.cachedRows == nil && layout.cachedColumns == nil)
    let rows = try #require(grid.accessibilityRows() as? [NSAccessibilityElement])
    #expect(layout.cachedColumns == nil)
    let columns = try #require(grid.accessibilityColumns() as? [NSAccessibilityElement])
    for axes in [rows, columns] {
      #expect(axes.map { $0.accessibilityIndex() } == Array(start...last))
      #expect(axes.last?.accessibilityChildren() as? [AndroidElement] == [cell])
    }
    #expect(grid.accessibilityVisibleRows()?.count == count)
  }

  @Test func aLongTableKeepsEveryRowAndItsCells() throws {
    let count = 1_600
    let tree = makeTree()
    let rows = (0..<count).map { row in
      """
      {"id":\(2 * row + 2),"role":"group","bounds":[0,0,80,8],"children":[\(2 * row + 3)]},
      {"id":\(2 * row + 3),"role":"cell","bounds":[0,0,80,8],"children":[],
       "row":\(row),"rowSpan":\(row == 7 ? 2 : 1),"column":\(row == 7 ? 1 : 0),"columnSpan":1}
      """
    }
    let children = (0..<count).map { String(2 * $0 + 2) }.joined(separator: ",")
    tree.apply(try snapshot("""
      {"id":1,"role":"grid","bounds":[0,0,100,80],"children":[\(children)]},
      \(rows.joined(separator: ","))
      """))
    let grid = try #require(tree.roots.first as? AndroidElement)
    let axes = try #require(grid.accessibilityRows() as? [NSAccessibilityElement])
    #expect(axes.map { $0.accessibilityIndex() } == Array(0..<count))
    for (row, axis) in axes.enumerated() {
      let ids = (axis.accessibilityChildren() as? [AndroidElement])?.map(\.state.id)
      // The cell of row 7 also covers row 8, one column to the right.
      #expect(ids == (row == 8 ? [2 * row + 3, 2 * row + 1] : [2 * row + 3]))
    }
    let columns = try #require(grid.accessibilityColumns() as? [NSAccessibilityElement])
    #expect(columns.map { $0.accessibilityChildren()?.count } == [count - 1, 1])
  }

  @Test func showsTheFirstPositionsOfASpanThatCoversTooMany() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"grid","bounds":[0,0,100,80],"children":[2]},
      {"id":2,"role":"cell","bounds":[0,0,80,40],"children":[],
       "row":0,"rowSpan":\(Int.max),"column":5000}
      """))
    let grid = try #require(tree.roots.first as? AndroidElement)
    #expect(grid.accessibilityRowCount() == Int.max)
    let rows = try #require(grid.accessibilityRows() as? [NSAccessibilityElement])
    #expect(rows.map { $0.accessibilityIndex() } == Array(0..<6_000))
    #expect(rows.last?.accessibilityChildren()?.count == 1)
    #expect(grid.accessibilityColumnCount() == 5001)
    #expect(grid.accessibilityColumns()?.count == 1)
    let cell = grid.accessibilityCell(forColumn: 5000, row: Int.max - 1)
    #expect(cell as? AndroidElement === grid.state.children.first)
  }

  /// One position past the limit once left the table without any rows.
  @Test(arguments: [5_999, 6_000]) func aLongTableLosesOnlyItsLastRows(span: Int) throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"grid","bounds":[0,0,100,80],"children":[2,3]},
      {"id":2,"role":"cell","bounds":[0,0,80,40],"children":[],
       "row":0,"rowSpan":\(span),"column":0},
      {"id":3,"role":"cell","bounds":[0,40,80,80],"children":[],"row":\(span),"column":0}
      """))
    let grid = try #require(tree.roots.first as? AndroidElement)
    let rows = try #require(grid.accessibilityRows() as? [NSAccessibilityElement])
    #expect(rows.count == 6_000)
    let last = (rows.last?.accessibilityChildren() as? [AndroidElement])?.map(\.state.id)
    #expect(last == [span == 5_999 ? 3 : 2])
    #expect(grid.accessibilityRowCount() == span + 1)
    let cell = grid.accessibilityCell(forColumn: 0, row: span) as? AndroidElement
    #expect(cell?.state.id == 3)
  }

  @Test func truncationStopsQueuedAndNewEditsUntilTheFieldRecovers() throws {
    let tree = makeTree()
    func field(_ cut: Bool) -> String {
      """
      {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],"value":"abc",
       "help":"Address","truncated":\(cut),"actions":["setText","setSelection"]}
      """
    }
    var requests: [ElementAction] = []
    tree.send = { requests.append($0) }
    tree.apply(try snapshot(field(false)))
    let item = try #require(tree.roots.first as? AndroidElement)
    let selection = NSRange(location: 0, length: 1)
    item.setAccessibilityValue("xyz")
    item.setAccessibilitySelectedTextRange(selection)
    #expect(requests.map { $0.canSend } == [true, true])
    tree.apply(try snapshot(field(true), seq: 2))
    #expect(requests.map { $0.canSend } == [false, false])
    #expect(item.accessibilityValue() as? String == "abc")
    #expect(item.accessibilityHelp() == "Some content was omitted. Address")
    let setters = ["setAccessibilityValue:", "setAccessibilitySelectedTextRange:"]
    for name in setters { #expect(!item.isAccessibilitySelectorAllowed(NSSelectorFromString(name))) }
    item.setAccessibilityValue("abc")
    item.setAccessibilitySelectedTextRange(selection)
    #expect(requests.count == 2)
    tree.apply(try snapshot(field(false), seq: 3))
    #expect(item.accessibilityHelp() == "Address")
    for name in setters { #expect(item.isAccessibilitySelectorAllowed(NSSelectorFromString(name))) }
  }

  @Test func headingRotorTargetsTheControlInItsOwnWindow() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"window","bounds":[0,0,80,100],"children":[3,2]},
      {"id":2,"role":"heading","bounds":[0,20,80,40],"children":[],"value":"Next"},
      {"id":3,"role":"button","heading":true,"label":"Open","bounds":[0,0,80,20],
       "children":[],"actions":["click"]},
      {"id":4,"role":"heading","bounds":[0,0,80,20],"children":[],"value":"Other"}
      """, roots: [1, 4]))
    let window = try #require(tree.roots.first as? AndroidElement)
    let button = try #require(window.state.children.first)
    let rotor = try #require(window.accessibilityCustomRotors().first)
    #expect(rotor.type == .heading)
    #expect(rotor.itemSearchDelegate === window)
    #expect(button.accessibilityCustomRotors().isEmpty)
    #expect(button.accessibilityRole() == .button)
    #expect(button.accessibilityPerformPress())
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .next
    search.filterString = ""
    let first = try #require(window.rotor(rotor, resultFor: search))
    #expect(first.targetElement === button)
    #expect(first.customLabel == "Open")
    search.currentItem = first
    let second = try #require(window.rotor(rotor, resultFor: search))
    #expect(second.customLabel == "Next")
    search.currentItem = second
    #expect(window.rotor(rotor, resultFor: search) == nil)
    tree.clear()
    search.currentItem = nil
    #expect(window.rotor(rotor, resultFor: search) == nil)
  }

  @Test func landmarkRotorFollowsTitleChangesAndDropsRemovedTargets() throws {
    let tree = makeTree()
    func nodes(_ title: String) -> String {
      """
      {"id":1,"role":"window","bounds":[0,0,80,100],"children":[2]},
      {"id":2,"role":"group","bounds":[0,0,80,40],"children":[],
       "paneTitle":"Mail","containerTitle":"\(title)","label":"Messages"}
      """
    }
    tree.apply(try snapshot(nodes("Inbox")))
    let window = try #require(tree.roots.first as? AndroidElement)
    let group = try #require(window.state.children.first)
    let rotor = try #require(window.accessibilityCustomRotors().first)
    #expect(rotor.type == .landmark)
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .previous
    search.filterString = "inbox"
    let first = try #require(window.rotor(rotor, resultFor: search))
    #expect(first.targetElement === group)
    let identifier = group.accessibilityIdentifier()
    #expect(identifier == "android-2")
    #expect(identifier != window.accessibilityIdentifier())
    #expect(first.customLabel == "Mail, Inbox")
    #expect(group.accessibilityLabel() == "Messages")

    var changed = false
    tree.post = { _, name in if name == .layoutChanged { changed = true } }
    tree.apply(try snapshot(nodes("Sent"), seq: 2))
    #expect(changed)
    #expect(window.rotor(rotor, resultFor: search) == nil)
    search.filterString = ""
    let updated = try #require(window.rotor(rotor, resultFor: search))
    #expect(updated.customLabel == "Mail, Sent")
    #expect(updated.targetElement === group)
    #expect(group.accessibilityIdentifier() == identifier)
    tree.apply(try snapshot(#"{"id":1,"role":"window","bounds":[0,0,80,100],"children":[]}"#, seq: 3))
    #expect(window.accessibilityCustomRotors().isEmpty)
    #expect(window.rotor(rotor, resultFor: search) == nil)
  }

  @Test func formErrorRotorTargetsTheOriginalFieldUntilCorrected() throws {
    let tree = makeTree()
    tree.send = { _ in Issue.record("Searching the rotor sent an Android action") }
    func nodes(_ error: String) -> String {
      """
      {"id":1,"role":"window","bounds":[0,0,80,100],"children":[2]},
      {"id":2,"role":"textField","bounds":[0,0,80,20],"children":[],"label":"Postal code",
       "error":"\(error)","value":"123","actions":["click","setText"]},
      {"id":3,"role":"window","bounds":[0,0,80,100],"children":[4]},
      {"id":4,"role":"textArea","bounds":[0,0,80,20],"children":[],"error":"Other window"}
      """
    }
    tree.apply(try snapshot(nodes("Too short"), roots: [1, 3]))
    let window = try #require(tree.element(id: 1))
    let field = try #require(tree.element(id: 2))
    let rotor = try #require(window.accessibilityCustomRotors().first)
    #expect(rotor.type == .custom && rotor.label == "Form errors")
    #expect(rotor.itemSearchDelegate === window)
    #expect(field.accessibilityCustomRotors().isEmpty)
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .next
    search.filterString = ""
    let first = try #require(window.rotor(rotor, resultFor: search))
    #expect(first.targetElement === field)
    #expect(first.customLabel == "Postal code, Too short")
    #expect(field.accessibilityValue() as? String == "123")
    search.currentItem = first
    #expect(window.rotor(rotor, resultFor: search) == nil)

    search.currentItem = nil
    var layoutChanged = false
    tree.post = { _, name in if name == .layoutChanged { layoutChanged = true } }
    tree.apply(try snapshot(nodes("Not found"), roots: [1, 3], seq: 2))
    #expect(!layoutChanged)
    let updated = try #require(window.rotor(rotor, resultFor: search))
    #expect(updated.targetElement === field)
    #expect(updated.customLabel == "Postal code, Not found")
    tree.apply(try snapshot(nodes(""), roots: [1, 3], seq: 3))
    #expect(layoutChanged)
    #expect(window.accessibilityCustomRotors().map(\.type) == [.textField])
    #expect(window.rotor(rotor, resultFor: search) == nil)
    #expect(tree.element(id: 3)?.accessibilityCustomRotors().map(\.type) == [.custom, .textField])
  }

  @Test func fieldRotorLeavesWebContentAndPasswordsOutAndNeverPresses() throws {
    let tree = makeTree()
    tree.send = { _ in Issue.record("A rotor jump sent an action") }
    tree.apply(try snapshot("""
      {"id":1,"role":"window","bounds":[0,0,80,100],"children":[2,4,5,6]},
      {"id":2,"role":"web","bounds":[0,0,80,30],"children":[3,7]},
      {"id":3,"role":"textField","bounds":[0,0,80,10],"children":[],"label":"Web field"},
      {"id":4,"role":"textField","bounds":[0,30,80,40],"children":[],"password":true},
      {"id":5,"role":"textArea","bounds":[0,40,80,60],"children":[],"hint":"Comment","actions":["click"]},
      {"id":6,"role":"textField","bounds":[0,60,80,80],"children":[],"value":"Draft"},
      {"id":7,"role":"link","bounds":[0,10,80,30],"children":[],"label":"Web link"}
      """))
    let window = try #require(tree.element(id: 1))
    #expect(window.accessibilityCustomRotors().map(\.type) == [.textField])
    let rotor = try #require(window.accessibilityCustomRotors().first)
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .next
    search.filterString = ""
    let comment = try #require(window.rotor(rotor, resultFor: search))
    #expect(comment.targetElement === tree.element(id: 5))
    #expect(comment.customLabel == "Comment")
    search.currentItem = comment
    let unnamed = try #require(window.rotor(rotor, resultFor: search))
    #expect(unnamed.targetElement === tree.element(id: 6))
    #expect(unnamed.customLabel != nil && unnamed.customLabel != "Draft")
    #expect(tree.focusedElement == nil)
  }

  @Test func linksRotorReusesTheLiveChildrenAndRejectsReplacedSpans() throws {
    let tree = makeTree()
    func nodes(_ name: String) -> String {
      """
      {"id":1,"role":"window","bounds":[0,0,80,80],"children":[2,3]},
      {"id":2,"role":"link","bounds":[0,0,80,20],"children":[],"label":"About","actions":["click"]},
      {"id":3,"role":"text","bounds":[0,20,80,40],"children":[],"value":"Read \(name) or terms",
       "links":[{"start":5,"end":9,"action":1},{"start":13,"end":18,"action":2}],
       "actions":[{"id":1,"label":"Open"},{"id":2,"label":"Terms"}]},
      {"id":4,"role":"link","bounds":[0,0,80,20],"children":[],"label":"Elsewhere"}
      """
    }
    var requests: [ElementAction] = []
    tree.send = { requests.append($0) }
    tree.apply(try snapshot(nodes("help"), roots: [1, 4]))
    let window = try #require(tree.element(id: 1))
    let paragraph = try #require(tree.element(id: 3))
    let rotor = try #require(window.accessibilityCustomRotors().first)
    #expect(rotor.type == .link)
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .next
    search.filterString = ""
    let about = try #require(window.rotor(rotor, resultFor: search))
    #expect(about.targetElement === tree.element(id: 2))
    search.currentItem = about
    let help = try #require(window.rotor(rotor, resultFor: search))
    let link = try #require(help.targetElement as? InlineLink)
    #expect(link === paragraph.state.links.first)
    #expect(help.customLabel == "help")
    search.currentItem = help
    let terms = try #require(window.rotor(rotor, resultFor: search))
    #expect(terms.targetElement === paragraph.state.links.last)
    #expect(terms.customLabel == "terms")
    search.currentItem = terms
    #expect(window.rotor(rotor, resultFor: search) == nil)
    #expect(requests.isEmpty)
    #expect(link.accessibilityPerformPress())
    #expect(requests.first?.action == .custom(id: 1, label: "Open"))

    tree.apply(try snapshot(nodes("more"), roots: [1, 4], seq: 2))
    search.currentItem = help
    #expect(window.rotor(rotor, resultFor: search) == nil)
    #expect(!link.accessibilityPerformPress())
    search.currentItem = nil
    search.filterString = "mor"
    let replacement = try #require(window.rotor(rotor, resultFor: search))
    #expect(replacement.targetElement === paragraph.state.links.first)
    tree.clear()
    #expect(window.rotor(rotor, resultFor: search) == nil)
  }

  @Test func readsTheContainerTitleWhenAnUnnamedGroupChanges() throws {
    let tree = makeTree()
    func group(_ title: String) -> String {
      """
      {"id":1,"role":"group","bounds":[0,0,80,20],"children":[],"containerTitle":"\(title)"}
      """
    }
    tree.apply(try snapshot(group("Inbox")))
    let item = try #require(tree.roots.first as? AndroidElement)
    #expect(item.accessibilityLabel() == "Inbox")
    var changed = false
    tree.post = { _, name in if name == .titleChanged { changed = true } }
    tree.apply(try snapshot(group("Sent"), seq: 2))
    #expect(changed)
    #expect(item.accessibilityLabel() == "Sent")
  }

  @Test(arguments: ["textField", "text", "button"])
  func flagsIncompleteRolesWithoutChangingNamesOrValues(role: String) throws {
    let tree = makeTree()
    func node(_ cut: Bool) -> String {
      let content = role == "button" ? #""label":"Open""# : #""value":"Prefix""#
      return """
        {"id":1,"role":"\(role)","bounds":[0,0,80,20],"children":[],\(content),"truncated":\(cut)}
        """
    }
    tree.apply(try snapshot(node(false)))
    let item = try #require(tree.roots.first as? AndroidElement)
    let original = item.accessibilityRoleDescription()
    let standard = try #require(item.accessibilityRole()?.description(with: nil))
    tree.apply(try snapshot(node(true), seq: 2))
    #expect(item.accessibilityRoleDescription() == "incomplete " + standard)
    if role == "button" {
      #expect(item.accessibilityTitle() == "Open")
    } else {
      #expect(item.accessibilityValue() as? String == "Prefix")
    }
    tree.apply(try snapshot(node(false), seq: 3))
    #expect(item.accessibilityRoleDescription() == original)
  }

  @Test func headingRotorUsesTheFirstTextInTheGroupAndTargetsTheGroup() throws {
    let tree = makeTree()
    tree.apply(try snapshot("""
      {"id":1,"role":"window","bounds":[0,0,80,100],"children":[2]},
      {"id":2,"role":"group","bounds":[0,0,80,60],"children":[3,4],"heading":true},
      {"id":3,"role":"group","bounds":[0,0,80,20],"children":[5]},
      {"id":4,"role":"text","bounds":[0,20,80,40],"children":[],"value":"Later"},
      {"id":5,"role":"text","bounds":[0,0,80,20],"children":[],"value":"Inbox"}
      """))
    let window = try #require(tree.roots.first as? AndroidElement)
    let group = try #require(window.state.children.first)
    let rotor = try #require(window.accessibilityCustomRotors().first)
    let search = NSAccessibilityCustomRotor.SearchParameters()
    search.searchDirection = .next
    search.filterString = ""
    let result = try #require(window.rotor(rotor, resultFor: search))
    #expect(result.customLabel == "Inbox")
    #expect(result.targetElement === group)
    #expect(group.accessibilityLabel() == nil)
  }

  @Test func mapsTablesRangesAndState() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot("""
        {"id":1,"role":"grid","bounds":[0,0,200,400],"children":[2],"rows":4,"columns":3},
        {"id":2,"role":"cell","bounds":[0,1,100,100],"children":[3,4],"row":1,"rowSpan":2,
         "column":0,"columnSpan":2,"selected":true},
        {"id":3,"role":"switch","bounds":[0,1,20,20],"children":[],"checked":2,"enabled":false,
         "state":"Mixed","actions":["click"]},
        {"id":4,"role":"slider","bounds":[30,1,40,20],"children":[],
         "range":{"min":-1,"max":1,"current":0.5}}
        """))
    let grid = try #require(tree.roots.first as? AndroidElement)
    #expect(grid.accessibilityRole() == .table)
    #expect(grid.accessibilityRowCount() == 4)
    #expect(grid.accessibilityColumnCount() == 3)
    let cell = try #require(grid.accessibilityCell(forColumn: 1, row: 2) as? AndroidElement)
    #expect(cell.isAccessibilitySelected())
    #expect(grid.accessibilityCell(forColumn: 2, row: 2) == nil)
    let toggle = try #require(cell.state.children.first)
    #expect(toggle.accessibilityRole() == .checkBox)
    #expect(toggle.accessibilityValue() as? Int == 2)
    #expect(toggle.accessibilityValueDescription() != nil)
    #expect(!toggle.accessibilityPerformPress())
    let slider = try #require(cell.state.children.last)
    #expect(slider.accessibilityMinValue() as? Double == -1)
    #expect(slider.accessibilityMaxValue() as? Double == 1)
    #expect(slider.accessibilityValue() as? Double == 0.5)
  }

  @Test func advertisesStandardActionsOnlyThroughAllowedSelectors() throws {
    let tree = makeTree()
    tree.apply(
      try snapshot("""
        {"id":1,"role":"button","bounds":[0,0,10,10],"children":[],
         "actions":["increment","longClick","click","scrollForward",{"id":22,"label":"Pin"}]}
        """))
    let button = try #require(tree.roots.first as? AndroidElement)
    var actions: [GuestAccessibilityAction] = []
    tree.send = { actions.append($0.action) }
    let page = NSAccessibility.Action(rawValue: "AXScrollDownByPage")
    #expect(button.accessibilityActionNames() == [page])
    #expect(button.isAccessibilitySelectorAllowed(NSSelectorFromString("accessibilityPerformPress")))
    #expect(button.isAccessibilitySelectorAllowed(NSSelectorFromString("accessibilityPerformShowMenu")))
    #expect(button.isAccessibilitySelectorAllowed(NSSelectorFromString("accessibilityPerformIncrement")))
    #expect(!button.isAccessibilitySelectorAllowed(NSSelectorFromString("accessibilityPerformDecrement")))
    button.accessibilityPerformAction(page)
    #expect(actions == [.named("scrollForward")])
    actions = []
    #expect(button.accessibilityPerformPress())
    #expect(button.accessibilityPerformShowMenu())
    #expect(button.accessibilityPerformIncrement())
    #expect(!button.accessibilityPerformDecrement())
    let custom = try #require(button.accessibilityCustomActions())
    try #require(custom.count == 2)
    #expect(custom[0].handler?() == true)
    #expect(custom[1].handler?() == true)
    guard actions == [
      .named("click"), .named("longClick"), .named("increment"), .named("scrollForward"),
      .custom(id: 22, label: "Pin"),
    ] else {
      Issue.record("Wrong action order or arguments.")
      return
    }
    tree.clear()
    #expect(custom[1].handler?() == false)
  }
}
