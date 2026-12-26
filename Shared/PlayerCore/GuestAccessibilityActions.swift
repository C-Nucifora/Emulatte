import Foundation

/// Only the entries below become AppKit objects. Native selectors still use the guest's actions.
package struct GuestAccessibilityActions: Sendable {
  package struct Link: Equatable, Sendable {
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
  private static let menuLimit = 64
  package private(set) var links: [Link] = []
  package private(set) var menu: [MenuItem] = []
  package private(set) var menuLinks: [Link] = []
  package private(set) var incomplete = false

  package init(_ node: GuestAccessibilityNode? = nil) {
    guard let node, node.password != true, node.role != .window, let actions = node.actions else {
      return
    }
    let spans = node.links ?? []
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
    for span in spans.sorted(by: { $0.start < $1.start }) {
      guard let action = targets[span.action], span.start >= 0, span.start < span.end,
        span.end <= length else { continue }
      let range = NSRange(location: span.start, length: span.end - span.start)
      // Repeated spans can otherwise copy the entire reply for every link.
      guard range.length <= Self.linkLengthLimit else {
        incomplete = true
        continue
      }
      // Foundation on macOS can turn a partial character into a substring.
      // Require both UTF-16 positions to be exact Swift Character boundaries.
      let lower = units.index(units.startIndex, offsetBy: span.start)
      let upper = units.index(lower, offsetBy: range.length)
      guard let start = String.Index(lower, within: value),
        let end = String.Index(upper, within: value) else { continue }
      let indices = start..<end
      // Android normally sends a single whole-text link as a link control.
      // If it also sends a span, don't make a second stop for the same text.
      let whole = range.length == length
        && (node.role == .link || (node.role == .text && spans.count == 1))
      if !whole && links.count < Self.linkLimit {
        links.append(Link(range: range, text: String(value[indices]), action: action))
      } else {
        if !whole { incomplete = true }
        guard menuLinks.count < slots else {
          incomplete = true
          break
        }
        menuLinks.append(Link(range: range, text: String(value[indices]), action: action))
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
