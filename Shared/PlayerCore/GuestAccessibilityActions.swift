import Foundation

/// Only the entries below become AppKit objects. Native selectors still use the guest's actions.
package struct GuestAccessibilityActions: Sendable {
  package struct Link: Equatable, Sendable {
    // Distinct guest spans can widen to the same display range. Keep the
    // original offsets in equality so retained actions still go stale.
    let source: GuestAccessibilityNode.Link
    package let range: NSRange
    package let text: String
    package let action: GuestAccessibilityAction
  }

  package struct MenuItem: Sendable {
    package let name: String
    package let action: GuestAccessibilityAction
  }

  private static let linkLimit = 64
  private static let linkLengthLimit = 4096
  // A11yTree.java:266 reserves positive IDs below this for links.
  private static let firstAppActionID = 0x02000000
  private static let menuLimit = 64
  package private(set) var links: [Link] = []
  package private(set) var menu: [MenuItem] = []
  package private(set) var menuLinks: [Link] = []
  package private(set) var incomplete = false

  package init(_ node: GuestAccessibilityNode? = nil) {
    self.init(node) { _ in }
  }

  /// `walked` gets the UTF-16 length of each character that the search for link edges visits.
  init(_ node: GuestAccessibilityNode?, walked: (Int) -> Void) {
    guard let node, node.password != true, node.role != .window else { return }
    let spans = node.links ?? []
    incomplete = node.omittedLinks
    guard let actions = node.actions else { return }
    let linkIDs = Set(spans.map(\.action))
    var targets: [Int: GuestAccessibilityAction] = [:]
    var standard: Set<String> = []
    // Android sends named commands first. Reserve them even if a guest interleaves
    // app actions, and count each named command only once.
    for action in actions {
      switch action {
      case .named(let name):
        if let title = Self.titles[name], standard.insert(name).inserted {
          menu.append(MenuItem(name: title, action: action))
        }
      case .custom(let id, _) where linkIDs.contains(id):
        targets[id] = action
      default: break
      }
    }
    for case let .custom(id, label) in actions where !linkIDs.contains(id) && !label.isEmpty {
      // An omitted link must not reappear under its action label.
      if node.omittedLinks && (1..<Self.firstAppActionID).contains(id) { continue }
      guard menu.count < Self.menuLimit else {
        incomplete = true
        break
      }
      menu.append(MenuItem(name: label, action: .custom(id: id, label: label)))
    }

    guard !targets.isEmpty, let value = node.value else { return }
    let length = value.utf16.count
    // Take the first 64 valid spans by UTF-16 start offset, keeping guest order for ties.
    // Give spare menu slots to links without a child first. Stop before
    // copying any text that won't be used by either navigation path.
    let slots = Self.menuLimit - menu.count
    // Where each character starts, and where the last one ends. Asking the string about each span
    // would walk a very long character again every time. This walks the text once.
    var edges = [(units: 0, index: value.startIndex)]
    while let last = edges.last, last.index < value.endIndex {
      let units = value[last.index].utf16.count
      walked(units)
      edges.append((last.units + units, value.index(after: last.index)))
    }
    func edge(_ matches: (Int) -> Bool) -> Int {
      // The first edge that matches. Matching edges all come after the others.
      var low = 0
      var high = edges.count
      while low < high {
        let middle = (low + high) / 2
        if matches(edges[middle].units) { high = middle } else { low = middle + 1 }
      }
      return low
    }
    for span in spans.sorted(by: { $0.start < $1.start }) {
      guard let action = targets[span.action], span.start >= 0, span.start < span.end,
        span.end <= length else { continue }
      // Limit the copy both before and after including partial characters.
      let size = span.end - span.start
      guard size <= Self.linkLengthLimit else {
        incomplete = true
        continue
      }
      // If Android put an end inside a Swift Character, even inside a surrogate pair, take all of it.
      let start = edges[edge { $0 > span.start } - 1]
      let end = edges[edge { $0 >= span.end }]
      let range = NSRange(location: start.units, length: end.units - start.units)
      guard range.length <= Self.linkLengthLimit else {
        incomplete = true
        continue
      }
      let text = String(value[start.index..<end.index])
      // Android normally sends a single whole-text link as a link control.
      // If it also sends a span, don't make a second stop for the same text.
      let whole = size == length
        && (node.role == .link || (node.role == .text && spans.count == 1))
      if !whole && links.count < Self.linkLimit {
        links.append(Link(source: span, range: range, text: text, action: action))
      } else {
        if !whole { incomplete = true }
        guard menuLinks.count < slots else {
          incomplete = true
          break
        }
        menuLinks.append(Link(source: span, range: range, text: text, action: action))
      }
    }
    // Keep an Actions menu fallback until VoiceOver navigation is verified on a Mac.
    let remaining = slots - menuLinks.count
    menuLinks.append(contentsOf: links.prefix(remaining))
    if links.count > remaining { incomplete = true }
  }

  private static let titles = [
    "expand": "Expand", "collapse": "Collapse", "dismiss": "Dismiss",
    "scrollForward": "Scroll forward", "scrollBackward": "Scroll backward",
    "scrollUp": "Scroll up", "scrollDown": "Scroll down",
    "scrollLeft": "Scroll left", "scrollRight": "Scroll right",
  ]
}
