import Foundation

/// One budget for a reply, spent in wire order before the tree reaches AppKit.
struct AccessibilityBudget {
  static let nodeLimit = 6_000
  static let levels = 128
  static let stringBytes = 16 << 10
  private var references = 6_000
  var spans = 105_000
  private var named = 90_000
  private var custom = 105_000
  private static let commandBytes = 64
  private var textBytes = 6 << 20
  var truncated = false

  /// Count UTF-8 bytes, but keep only whole characters in text the person will hear.
  mutating func text(_ value: String?, cut: inout Bool, allowPrefix: Bool = true) -> String? {
    guard let value else { return nil }
    let bytes = value.utf8
    let limit = min(Self.stringBytes, textBytes)
    if bytes.count <= limit {
      textBytes -= bytes.count
      return value
    }
    cut = true
    guard allowPrefix, limit > 0 else { return nil }
    let boundary = bytes.index(bytes.startIndex, offsetBy: limit)
    // A valid scalar boundary can still separate a letter from its accent.
    let end = String.Index(boundary, within: value)
      ?? value.indices.prefix(while: { $0 < boundary }).last
      ?? value.startIndex
    textBytes -= bytes[..<end].count
    return end == value.startIndex ? nil : String(value[..<end])
  }

  mutating func readActions(
    _ values: inout any UnkeyedDecodingContainer, cut: inout Bool
  ) throws -> [GuestAccessibilityAction] {
    var result: [GuestAccessibilityAction] = []
    var local = 60
    // The two kinds share a wire array. Once custom actions run out, skip
    // their payloads but still look for named commands later in this node.
    while !values.isAtEnd && (custom > 0 || (local > 0 && named > 0)) {
      let action: GuestAccessibilityAction
      if custom == 0 {
        guard let name = try GuestAccessibilityAction.readNameSkippingCustom(in: &values) else {
          cut = true
          continue
        }
        action = .named(name)
      } else {
        action = try values.decode(GuestAccessibilityAction.self)
      }
      switch action {
      case .named(let name):
        guard named > 0 else {
          cut = true
          continue
        }
        named -= 1
        // A shortened identifier could invoke a different command.
        guard local > 0, name.utf8.count <= Self.commandBytes else {
          cut = true
          continue
        }
        local -= 1
        result.append(action)
      case .custom(let id, let label):
        custom -= 1
        result.append(.custom(id: id, label: text(label, cut: &cut) ?? ""))
      }
    }
    if !values.isAtEnd { cut = true }
    return result
  }

  mutating func readIDs(_ values: inout any UnkeyedDecodingContainer, cut: inout Bool) throws -> [Int] {
    var ids: [Int] = []
    while references > 0 && !values.isAtEnd {
      ids.append(try values.decode(Int.self))
      references -= 1
    }
    if !values.isAtEnd { cut = true }
    return ids
  }
}

public struct GuestAccessibilitySnapshot: Decodable, Sendable {
  /// The most nodes that one snapshot keeps.
  package static let nodeLimit = AccessibilityBudget.nodeLimit

  public let seq: Int
  public let roots: [Int]
  public let focus: Int?
  public let truncated: Bool
  public let nodes: [GuestAccessibilityNode]
  /// Reachable nodes in reading order, with each parent before its children.
  package let readingOrder: [(index: Int, parentID: Int?)]

  private enum Key: CodingKey { case seq, roots, focus, truncated, nodes }

  public init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: Key.self)
    seq = try fields.decode(Int.self, forKey: .seq)
    focus = try fields.decodeIfPresent(Int.self, forKey: .focus)
    let flag = try fields.decode(Bool.self, forKey: .truncated)
    var budget = AccessibilityBudget()
    var omitted = false
    var ids = try fields.nestedUnkeyedContainer(forKey: .roots)
    roots = try budget.readIDs(&ids, cut: &omitted)
    var items = try fields.nestedUnkeyedContainer(forKey: .nodes)
    var kept: [GuestAccessibilityNode] = []
    if let count = items.count { kept.reserveCapacity(min(count, AccessibilityBudget.nodeLimit)) }
    while !items.isAtEnd && kept.count < AccessibilityBudget.nodeLimit {
      kept.append(try GuestAccessibilityNode(from: items.superDecoder(), budget: &budget))
    }
    if !items.isAtEnd { omitted = true }
    // Older guests could copy another editor's description or entered text into
    // a field's name. Check the original strings before changing any references.
    if kept.contains(where: { $0.labeledBy != nil }) {
      let editors = Dictionary(
        kept.lazy.filter { $0.role.isField }.map { ($0.id, ($0.label, $0.value, $0.hint)) },
        uniquingKeysWith: { first, _ in first })
      for index in kept.indices {
        guard let id = kept[index].labeledBy, let (name, value, hint) = editors[id] else { continue }
        kept[index].labeledBy = nil
        if kept[index].role.isField, kept[index].id != id, let label = kept[index].label,
          label == value || label == name || label == hint
        {
          kept[index].label = nil
        }
      }
    }
    // Resolve cycles, repeated IDs and multiple parents once, before AppKit gets the tree.
    var indices = Dictionary(
      kept.indices.map { (kept[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
    var pending = roots.reversed().map { ($0, 1, nil as Int?) }
    var order: [(index: Int, parentID: Int?)] = []
    order.reserveCapacity(kept.count)
    var warnRoot = omitted
    while let (id, level, parentID) = pending.popLast() {
      guard id > 0, let index = indices.removeValue(forKey: id) else { continue }
      order.append((index, parentID))
      if warnRoot {
        kept[index].truncated = true
        warnRoot = false
      }
      if level == AccessibilityBudget.levels && !kept[index].children.isEmpty {
        kept[index].children = []
        kept[index].truncated = true
        omitted = true
      } else {
        for child in kept[index].children.reversed() { pending.append((child, level + 1, id)) }
      }
    }
    readingOrder = order
    nodes = kept
    truncated = flag || omitted || budget.truncated
  }
}
