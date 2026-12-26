import Foundation

/// Entries follow the reachable tree in reading order. Keep ordinary nodes
/// as starting points for a search from the current VoiceOver cursor.
package struct GuestAccessibilityNavigation: Equatable, Sendable {
  package enum Kind: Sendable { case heading, landmark, formError, textField, link }

  package struct Item: Equatable, Sendable {
    package let id: Int
    package let label: String?
    package var inlineIndex: Int?
  }

  private struct Entry: Equatable, Sendable {
    let id: Int
    let isHeading: Bool
    var heading: String?
    let landmark: String?
    let formError: String?
    let isField: Bool
    let field: String?
    let linkStart: Int
    let isLink: Bool
    var inlineStart: Int?
    let notice: String?
    var descendantNotice: String?
  }

  private struct UnnamedHeading: Equatable, Sendable {
    let index: Int
    let depth: Int
  }

  private var entries: [Entry] = []
  private var links: [Item] = []
  private var positions: [Int: Int] = [:]
  private var unnamed: [UnnamedHeading] = []
  package private(set) var hasHeadings = false
  package private(set) var hasLandmarks = false
  package private(set) var hasFormErrors = false
  package private(set) var hasTextFields = false
  package var hasLinks: Bool { !links.isEmpty }
  package var isEmpty: Bool {
    !hasHeadings && !hasLandmarks && !hasFormErrors && !hasTextFields && !hasLinks
  }

  package init() {}

  package mutating func append(_ node: GuestAccessibilityNode, depth: Int = 0, inWebArea: Bool = false) {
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
    let formError = Self.formErrorLabel(node)
    if formError != nil { hasFormErrors = true }
    let native = !inWebArea && node.password != true
    let isField = native && node.role.isField
    let isLink = native && node.role == .link
    if isField { hasTextFields = true }
    positions[node.id] = entries.count
    entries.append(
      Entry(
        id: node.id, isHeading: isHeading, heading: heading,
        landmark: titles.isEmpty ? nil : titles.joined(separator: ", "),
        formError: formError, isField: isField, field: isField ? Self.fieldName(node) : nil,
        linkStart: links.count, isLink: isLink, notice: node.truncationNotice))
    if isLink {
      let name = [node.label, node.value].compactMap { $0 }.first { !$0.allSatisfy(\.isWhitespace) }
      links.append(Item(id: node.id, label: name))
    }
  }

  /// AXChildren places the existing span children after the Android children.
  /// A field's spans can contain entered text. Keep them out of the window's list.
  package mutating func appendInlineLinks(
    of node: GuestAccessibilityNode, links children: [GuestAccessibilityActions.Link]
  ) {
    guard !children.isEmpty, node.password != true, !node.role.isField,
      let position = positions[node.id] else { return }
    entries[position].inlineStart = links.count
    for (index, child) in children.enumerated() {
      links.append(Item(id: node.id, label: child.text, inlineIndex: index))
    }
  }

  private static func fieldName(_ node: GuestAccessibilityNode) -> String? {
    [node.label, node.hint].compactMap { $0 }.first { !$0.allSatisfy(\.isWhitespace) }
  }

  private static func formErrorLabel(_ node: GuestAccessibilityNode) -> String? {
    guard let error = node.spokenError else { return nil }
    // Use the same error as the spoken role. Never name a field after its entered value.
    guard let name = fieldName(node), name != error else { return error }
    return name + ", " + error
  }

  package func search(
    _ kind: Kind, from current: Int?, inlineIndex: Int? = nil, backwards: Bool, filter: String
  ) -> Item? {
    if kind == .heading && !hasHeadings { return nil }
    if kind == .link {
      return searchLinks(from: current, inlineIndex: inlineIndex, backwards: backwards, filter: filter)
    }
    var index = backwards ? entries.count : -1
    if let current {
      guard let start = positions[current] else { return nil }
      index = start
    }
    while true {
      index += backwards ? -1 : 1
      guard entries.indices.contains(index) else { return nil }
      let entry = entries[index]
      let name: String?
      switch kind {
      case .heading:
        guard entry.isHeading else { continue }
        name = entry.heading
      case .landmark:
        guard let landmark = entry.landmark else { continue }
        name = landmark
      case .formError:
        guard let error = entry.formError else { continue }
        name = error
      case .textField:
        guard entry.isField else { continue }
        name = entry.field
      case .link: return nil
      }
      guard filter.isEmpty || name?.localizedStandardContains(filter) == true else { continue }
      // For an unnamed heading let AppKit describe the original element.
      let notice = entry.notice ?? (kind == .heading ? entry.descendantNotice : nil)
      let label = name.map { title in notice.map { title + ". " + $0 } ?? title }
      return Item(id: entry.id, label: label)
    }
  }

  private func searchLinks(
    from current: Int?, inlineIndex: Int?, backwards: Bool, filter: String
  ) -> Item? {
    var index = backwards ? links.count : -1
    if let current {
      guard let position = positions[current] else { return nil }
      let entry = entries[position]
      if let inlineIndex {
        guard let start = entry.inlineStart, inlineIndex >= 0, inlineIndex < links.count - start,
          links[start + inlineIndex].id == current else { return nil }
        index = start + inlineIndex
      } else {
        // A non-link sits between two links. A link starts after itself.
        index = entry.linkStart - (!backwards && !entry.isLink ? 1 : 0)
      }
    }
    while true {
      index += backwards ? -1 : 1
      guard links.indices.contains(index) else { return nil }
      let item = links[index]
      guard filter.isEmpty || item.label?.localizedStandardContains(filter) == true else { continue }
      if let title = item.label, let position = positions[item.id], let notice = entries[position].notice {
        return Item(id: item.id, label: title + ". " + notice, inlineIndex: item.inlineIndex)
      }
      return item
    }
  }
}
