import Foundation

/// Entries follow the reachable tree in reading order. Keep ordinary nodes
/// as starting points for a search from the current VoiceOver cursor.
package struct GuestAccessibilityNavigation: Equatable, Sendable {
  package enum Kind: Sendable { case heading, landmark }

  package struct Item: Equatable, Sendable {
    package let id: Int
    package let label: String?
  }

  private struct Entry: Equatable, Sendable {
    let id: Int
    let isHeading: Bool
    var heading: String?
    let landmark: String?
    let notice: String?
    var descendantNotice: String?
  }

  private struct UnnamedHeading: Equatable, Sendable {
    let index: Int
    let depth: Int
  }

  private var entries: [Entry] = []
  private var unnamed: [UnnamedHeading] = []
  package private(set) var hasHeadings = false
  package private(set) var hasLandmarks = false

  package init() {}

  package mutating func append(_ node: GuestAccessibilityNode, depth: Int = 0) {
    // The tree visits each subtree in full. Drop unnamed headings before
    // visiting their siblings, even when some children were omitted.
    while let last = unnamed.last, last.depth >= depth { unnamed.removeLast() }
    let isHeading = node.password != true && (node.heading == true || node.role == .heading)
    // Only borrow static text. A field's value is never a heading name.
    let isText = node.password != true && (node.role == .text || node.role == .heading)
    var heading: String?
    if isHeading || (isText && !unnamed.isEmpty) {
      let name = [isText ? node.value : nil, node.displayLabel].compactMap { $0 }
        .first { !$0.allSatisfy(\.isWhitespace) }
      if isText, let name {
        for ancestor in unnamed {
          entries[ancestor.index].heading = name
          entries[ancestor.index].descendantNotice = node.truncationNotice
        }
        unnamed.removeAll()
      }
      if isHeading { heading = name }
    }
    if isHeading {
      if heading == nil && !node.children.isEmpty {
        unnamed.append(UnnamedHeading(index: entries.count, depth: depth))
      }
      // Legacy headings already use AXHeading. Only add the custom rotor
      // when the guest supplies a heading flag, then include both kinds.
      if node.heading == true { hasHeadings = true }
    }

    // A node is one destination, even when Android names both its pane
    // and its container. Don't repeat a title or replace the control label.
    var titles: [String] = []
    if node.password != true {
      for case let title? in [node.paneTitle, node.containerTitle]
      where !title.allSatisfy(\.isWhitespace) && !titles.contains(title) {
        titles.append(title)
      }
    }
    if !titles.isEmpty { hasLandmarks = true }
    entries.append(
      Entry(
        id: node.id, isHeading: isHeading, heading: heading,
        landmark: titles.isEmpty ? nil : titles.joined(separator: ", "), notice: node.truncationNotice))
  }

  package func search(
    _ kind: Kind, from current: Int?, backwards: Bool, filter: String
  ) -> Item? {
    guard kind == .heading ? hasHeadings : hasLandmarks else { return nil }
    var index = backwards ? entries.count : -1
    if let current {
      guard let start = entries.firstIndex(where: { $0.id == current }) else { return nil }
      index = start
    }
    while true {
      index += backwards ? -1 : 1
      guard entries.indices.contains(index) else { return nil }
      let entry = entries[index]
      guard kind == .heading ? entry.isHeading : entry.landmark != nil else { continue }
      let name = kind == .heading ? entry.heading : entry.landmark
      guard filter.isEmpty || name?.localizedStandardContains(filter) == true else { continue }
      // For an unnamed heading let AppKit describe the original element.
      let notice = entry.notice ?? (kind == .heading ? entry.descendantNotice : nil)
      let label = name.map { title in notice.map { title + ". " + $0 } ?? title }
      return Item(id: entry.id, label: label)
    }
  }
}
