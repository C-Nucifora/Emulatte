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
    let units = value.utf16
    let length = units.count
    // Take the first 64 valid spans by UTF-16 start offset, keeping guest order for ties.
    // Give spare menu slots to links without a child first. Stop before
    // copying any text that won't be used by either navigation path.
    let slots = Self.menuLimit - menu.count
    var start = value.startIndex
    // Where the last character that is too long for a link ends.
    var oversized = 0
    for span in spans.sorted(by: { $0.start < $1.start }) {
      guard let action = targets[span.action], span.start >= 0, span.start < span.end,
        span.end <= length else { continue }
      // Limit the copy both before and after including partial characters.
      let size = span.end - span.start
      guard size <= Self.linkLengthLimit else {
        incomplete = true
        continue
      }
      // Finding a boundary walks the whole character. Do that once for a long one, not for each
      // of a thousand spans inside it.
      guard span.start >= oversized else {
        incomplete = true
        continue
      }
      let lower = units.index(units.startIndex, offsetBy: span.start)
      let upper = units.index(lower, offsetBy: size)
      // Spans are ordered by start. Walk forward from the last aligned start
      // if Android put this one inside a Swift Character, even inside a surrogate pair.
      if let exact = String.Index(lower, within: value) {
        start = exact
      } else {
        while start < lower {
          let next = value.index(after: start)
          if next > lower { break }
          start = next
        }
      }
      var end = String.Index(upper, within: value) ?? start
      while end < upper { value.formIndex(after: &end) }
      let indices = start..<end
      let range = NSRange(indices, in: value)
      guard range.length <= Self.linkLengthLimit else {
        incomplete = true
        if value.index(after: start) == end { oversized = range.upperBound }
        continue
      }
      // Android normally sends a single whole-text link as a link control.
      // If it also sends a span, don't make a second stop for the same text.
      let whole = size == length
        && (node.role == .link || (node.role == .text && spans.count == 1))
      if !whole && links.count < Self.linkLimit {
        links.append(Link(source: span, range: range, text: String(value[indices]), action: action))
      } else {
        if !whole { incomplete = true }
        guard menuLinks.count < slots else {
          incomplete = true
          break
        }
        menuLinks.append(Link(source: span, range: range, text: String(value[indices]), action: action))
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
