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
    let length = value.utf16.count
    // Read the first 64 valid links by UTF-16 start offset, retaining guest order for ties.
    // Stop before constructing the 65th link. The remaining text stays in the value.
    for span in spans.sorted(by: { $0.start < $1.start }) {
      guard let action = targets[span.action], span.start >= 0, span.start < span.end,
        span.end <= length else { continue }
      let range = NSRange(location: span.start, length: span.end - span.start)
      // Repeated spans can otherwise copy the entire reply for every link.
      guard range.length <= Self.linkLengthLimit else {
        incomplete = true
        continue
      }
      guard let indices = Range(range, in: value) else { continue }
      guard links.count < Self.linkLimit else {
        incomplete = true
        break
      }
      links.append(Link(range: range, text: String(value[indices]), action: action))
    }
  }

  private static let titles = [
    "expand": "Expand", "collapse": "Collapse", "dismiss": "Dismiss",
    "scrollForward": "Scroll forward", "scrollBackward": "Scroll backward",
    "scrollUp": "Scroll up", "scrollDown": "Scroll down",
    "scrollLeft": "Scroll left", "scrollRight": "Scroll right",
  ]
}
