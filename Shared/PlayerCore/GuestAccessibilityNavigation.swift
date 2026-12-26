import Foundation

/// Entries follow the reachable tree in reading order. Keep ordinary nodes
/// as starting points for a search from the current VoiceOver cursor.
package struct GuestAccessibilityNavigation: Equatable, Sendable {
  package struct Item: Equatable, Sendable {
    package let id: Int
    package let label: String
  }

  private struct Entry: Equatable, Sendable {
    let id: Int
    let heading: String?
  }

  private var entries: [Entry] = []
  package private(set) var hasHeadings = false

  package init() {}

  package mutating func append(_ node: GuestAccessibilityNode) {
    var heading: String?
    if node.password != true, node.heading == true || node.role == .heading {
      // Keep the control's own name. Never use an editor's contents as a heading.
      let text = node.role == .text || node.role == .heading ? node.value : nil
      heading = [text, node.label].compactMap { $0 }.first { !$0.allSatisfy(\.isWhitespace) }
      // Legacy headings already use AXHeading. Only add the custom rotor
      // when the guest supplies a heading flag, then include both kinds.
      if node.heading == true && heading != nil { hasHeadings = true }
    }
    entries.append(Entry(id: node.id, heading: heading))
  }

  package func search(from current: Int?, backwards: Bool, filter: String) -> Item? {
    var index = backwards ? entries.count : -1
    if let current {
      guard let start = entries.firstIndex(where: { $0.id == current }) else { return nil }
      index = start
    }
    while true {
      index += backwards ? -1 : 1
      guard entries.indices.contains(index) else { return nil }
      let entry = entries[index]
      guard let name = entry.heading else { continue }
      if filter.isEmpty || name.localizedStandardContains(filter) {
        return Item(id: entry.id, label: name)
      }
    }
  }
}
