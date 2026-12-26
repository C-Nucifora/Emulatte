import Foundation

public enum GuestAccessibilityAction: Codable, Equatable, Sendable {
  case named(String)
  case custom(id: Int, label: String)

  private enum Key: CodingKey { case id, label }

  public init(from decoder: any Decoder) throws {
    if let name = try? decoder.singleValueContainer().decode(String.self) {
      self = .named(name)
    } else {
      let fields = try decoder.container(keyedBy: Key.self)
      self = .custom(
        id: try fields.decode(Int.self, forKey: .id),
        label: try fields.decodeIfPresent(String.self, forKey: .label) ?? "")
    }
  }

  /// After the custom allowance runs out, consume objects without decoding
  /// their labels or throwing a string type mismatch for each one.
  static func readNameSkippingCustom(in values: inout any UnkeyedDecodingContainer) throws -> String? {
    if (try? values.nestedContainer(keyedBy: Key.self)) != nil { return nil }
    let item = try values.superDecoder()
    return try? item.singleValueContainer().decode(String.self)
  }

  /// The label is for the Mac's action menu. Only the id goes back.
  public func encode(to encoder: any Encoder) throws {
    switch self {
    case .named(let name):
      var field = encoder.singleValueContainer()
      try field.encode(name)
    case .custom(let id, _):
      var fields = encoder.container(keyedBy: Key.self)
      try fields.encode(id, forKey: .id)
    }
  }
}

public struct GuestAccessibilityNode: Decodable, Sendable {
  public enum Role: String, Decodable, Sendable {
    case window, group, button, checkbox, `switch`, radio, text, heading, textField, textArea
    case image, link, slider, progress, popup, tab, tabs, list, grid, cell, scroll, dialog
    case menu, menuItem, toolbar, web, unknown

    package var isField: Bool { self == .textField || self == .textArea }

    public init(from decoder: any Decoder) throws {
      let name = try decoder.singleValueContainer().decode(String.self)
      self = Self(rawValue: name) ?? .unknown
    }
  }

  package enum Header: String, Sendable { case row, column }

  public struct Bounds: Decodable, Equatable, Sendable {
    public let left, top, right, bottom: Int

    public init(from decoder: any Decoder) throws {
      var edges = try decoder.unkeyedContainer()
      left = try edges.decode(Int.self)
      top = try edges.decode(Int.self)
      right = try edges.decode(Int.self)
      bottom = try edges.decode(Int.self)
    }
  }

  public struct Range: Decodable, Equatable, Sendable {
    public let min, max, current: Double
  }

  public struct Link: Decodable, Equatable, Sendable {
    public let start, end, action: Int
  }

  public let id: Int
  public let role: Role
  public let bounds: Bounds
  public internal(set) var children: [Int]
  public internal(set) var label: String?
  public let value, hint, state, help: String?
  public let error, roleDescription: String?
  public internal(set) var labeledBy: Int?
  public let links: [Link]?
  package let omittedLinks: Bool
  public let heading: Bool?
  public internal(set) var truncated: Bool?
  public let paneTitle, containerTitle: String?
  public let focused, selected, password, expanded: Bool?
  public let checked: Int?
  public let range: Range?
  public let rows, columns, row, column, rowSpan, columnSpan: Int?
  package let header: Header?
  package let rowHeader, columnHeader: Int?
  public let selection: [Int]?
  public let live: String?
  public let actions: [GuestAccessibilityAction]?
  private let enabled: Bool?
  public var isEnabled: Bool { enabled ?? true }

  package var textValue: String? {
    switch role {
    case .text: value ?? label
    case .textField, .textArea: value ?? ""
    default: nil
    }
  }

  /// Android sends UTF-16 text without the rendered glyphs. Use the whole
  /// composed character containing this code unit, including either half of a pair.
  package func characterRange(at index: Int) -> NSRange? {
    guard index >= 0, let textValue else { return nil }
    let text = textValue as NSString
    guard index < text.length else { return nil }
    // Foundation can split CRLF. Keep it together as in line navigation.
    if text.character(at: index) == 0x0D, index + 1 < text.length, text.character(at: index + 1) == 0x0A {
      return NSRange(location: index, length: 2)
    }
    if text.character(at: index) == 0x0A, index > 0, text.character(at: index - 1) == 0x0D {
      return NSRange(location: index - 1, length: 2)
    }
    return text.rangeOfComposedCharacterSequence(at: index)
  }

  /// The caller resolves IDs only within this collection. Use Android's totals,
  /// since the last visible cell in a sparse table need not be the last row.
  package func tableContext(
    in table: Self, rowTitle: Self?, columnTitle: Self?
  ) -> String? {
    guard header == nil, password != true, !role.isField else { return nil }
    var parts: [String] = []
    // Listen with VoiceOver's table announcements on and off before deciding
    // whether the header elements and index ranges already speak this context.
    var hasTitle = false
    func add(_ source: Self?, axis: Header, id: Int?) {
      guard let source, source.id == id, source.id != self.id, source.header == axis,
        let name = source.role == .heading ? source.value ?? source.label : source.label ?? source.value,
        !name.allSatisfy(\.isWhitespace)
      else { return }
      hasTitle = true
      let spoken = String(name.prefix(100))
      if name != label, name != value, !parts.contains(spoken) { parts.append(spoken) }
    }
    add(rowTitle, axis: .row, id: rowHeader)
    add(columnTitle, axis: .column, id: columnHeader)
    guard hasTitle else { return nil }

    func position(_ name: String, index: Int?, span: Int?, total: Int?) {
      let count = span ?? 1
      guard let index, index >= 0, count > 0, index <= Int.max - count else { return }
      var text = "\(name) \(index + 1)"
      if count > 1 { text += " through \(index + count)" }
      if let total, total >= index + count { text += " of \(total)" }
      parts.append(text)
    }
    position("row", index: row, span: rowSpan, total: table.rows)
    position("column", index: column, span: columnSpan, total: table.columns)
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }

  package var displayLabel: String? {
    guard role == .group, password != true, label == nil,
      let containerTitle, !containerTitle.allSatisfy(\.isWhitespace) else { return label }
    return containerTitle
  }

  // A missing action or label can set the flag even if the value is complete.
  var truncationNotice: String? { truncated == true ? "Some content was omitted." : nil }

  package var fieldError: String? {
    guard role.isField, password != true, let error, !error.allSatisfy(\.isWhitespace) else {
      return nil
    }
    return error
  }

  package var spokenRole: String? {
    guard password != true, let roleDescription, !roleDescription.allSatisfy(\.isWhitespace)
    else { return nil }
    return roleDescription
  }

  package var spokenError: String? {
    guard let fieldError else { return nil }
    // VoiceOver can repeat the role on every visit. Keep the full error in Help.
    let prefix = fieldError.prefix(200)
    return prefix.endIndex == fieldError.endIndex ? fieldError : String(prefix.dropLast()) + "…"
  }

  package var accessibilityHelp: String? {
    guard password != true else { return truncationNotice }
    var detail = help ?? (role.isField ? nil : hint)
    if let error = fieldError {
      // Android normally includes the error at the start of Help.
      if let tooltip = detail, !tooltip.isEmpty, tooltip != error, !tooltip.hasPrefix(error + ". ") {
        detail = error + ". " + tooltip
      } else if detail?.isEmpty != false {
        detail = error
      }
    }
    guard let notice = truncationNotice else { return detail }
    guard let detail, !detail.isEmpty else { return notice }
    return notice + " " + detail
  }

  package func permits(_ action: GuestAccessibilityAction, snapshotTruncated: Bool) -> Bool {
    switch action {
    case .named("setText"):
      // Older guests can mark only the snapshot, so absence of the node
      // flag cannot prove that a whole-value replacement is safe.
      return role.isField && truncated != true && !snapshotTruncated
    case .named("setSelection"):
      return role.isField && truncated != true
    default:
      return true
    }
  }
}

extension GuestAccessibilityNode {
  private enum Key: CodingKey {
    case id, role, bounds, children, label, value, hint, state, help, error, roleDescription
    case labeledBy, links, heading, truncated, paneTitle, containerTitle, focused, selected
    case password, expanded, checked, range, rows, columns, row, column, rowSpan, columnSpan
    case header, rowHeader, columnHeader, selection, live, actions, enabled
  }

  public init(from decoder: any Decoder) throws {
    var budget = AccessibilityBudget()
    try self.init(from: decoder, budget: &budget)
  }

  init(from decoder: any Decoder, budget: inout AccessibilityBudget) throws {
    let fields = try decoder.container(keyedBy: Key.self)
    var cut = false
    id = try fields.decode(Int.self, forKey: .id)
    let roleName = try fields.decode(String.self, forKey: .role)
    role = Role(rawValue: roleName) ?? .unknown
    if roleName.utf8.count > AccessibilityBudget.stringBytes { cut = true }
    bounds = try fields.decode(Bounds.self, forKey: .bounds)
    var ids = try fields.nestedUnkeyedContainer(forKey: .children)
    children = try budget.readIDs(&ids, cut: &cut)
    label = try budget.text(fields.decodeIfPresent(String.self, forKey: .label), cut: &cut)
    var shortened = false
    let original = try fields.decodeIfPresent(String.self, forKey: .value)
    value = budget.text(original, cut: &shortened)
    let retainedLength = shortened ? (value?.utf16.count ?? 0) : nil
    if shortened { cut = true }
    hint = try budget.text(fields.decodeIfPresent(String.self, forKey: .hint), cut: &cut)
    state = try budget.text(fields.decodeIfPresent(String.self, forKey: .state), cut: &cut)
    help = try budget.text(fields.decodeIfPresent(String.self, forKey: .help), cut: &cut)
    error = try budget.text(fields.decodeIfPresent(String.self, forKey: .error), cut: &cut)
    roleDescription = try budget.text(fields.decodeIfPresent(String.self, forKey: .roleDescription), cut: &cut)
    paneTitle = try budget.text(fields.decodeIfPresent(String.self, forKey: .paneTitle), cut: &cut)
    containerTitle = try budget.text(fields.decodeIfPresent(String.self, forKey: .containerTitle), cut: &cut)
    live = try budget.text(fields.decodeIfPresent(String.self, forKey: .live), cut: &cut, allowPrefix: false)
    labeledBy = try fields.decodeIfPresent(Int.self, forKey: .labeledBy)
    checked = try fields.decodeIfPresent(Int.self, forKey: .checked)
    rows = try fields.decodeIfPresent(Int.self, forKey: .rows)
    columns = try fields.decodeIfPresent(Int.self, forKey: .columns)
    row = try fields.decodeIfPresent(Int.self, forKey: .row)
    column = try fields.decodeIfPresent(Int.self, forKey: .column)
    rowSpan = try fields.decodeIfPresent(Int.self, forKey: .rowSpan)
    columnSpan = try fields.decodeIfPresent(Int.self, forKey: .columnSpan)
    heading = try fields.decodeIfPresent(Bool.self, forKey: .heading)
    focused = try fields.decodeIfPresent(Bool.self, forKey: .focused)
    selected = try fields.decodeIfPresent(Bool.self, forKey: .selected)
    password = try fields.decodeIfPresent(Bool.self, forKey: .password)
    // Optional metadata never changes the role or the original label.
    if password == true || role.isField {
      header = nil
      rowHeader = nil
      columnHeader = nil
    } else {
      let kind = try fields.decodeIfPresent(String.self, forKey: .header)
      header = kind.flatMap(Header.init(rawValue:))
      rowHeader = try fields.decodeIfPresent(Int.self, forKey: .rowHeader)
      columnHeader = try fields.decodeIfPresent(Int.self, forKey: .columnHeader)
    }
    expanded = try fields.decodeIfPresent(Bool.self, forKey: .expanded)
    enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled)
    range = try fields.decodeIfPresent(Range.self, forKey: .range)
    if fields.contains(.links), try !fields.decodeNil(forKey: .links) {
      var spans = try fields.nestedUnkeyedContainer(forKey: .links)
      // A text cut must not make a previously oversized value eligible for links.
      let oversized = shortened && (original?.utf16.count ?? 0) > GuestAccessibilityActions.linkValueLimit
      var kept: [Link] = []
      // Charge every examined span, including rejected ones, before sorting.
      while !oversized && !spans.isAtEnd && spans.currentIndex < 1024 && budget.spans > 0 {
        let span = try spans.decode(Link.self)
        budget.spans -= 1
        if let retainedLength, span.start < 0 || span.start >= span.end || span.end > retainedLength {
          continue
        }
        kept.append(span)
      }
      links = kept
      omittedLinks = !spans.isAtEnd || kept.count != spans.currentIndex
      if omittedLinks { cut = true }
    } else {
      links = nil
      omittedLinks = false
    }
    if fields.contains(.actions), try !fields.decodeNil(forKey: .actions) {
      var commands = try fields.nestedUnkeyedContainer(forKey: .actions)
      actions = try budget.readActions(&commands, cut: &cut)
    } else {
      actions = nil
    }

    if fields.contains(.selection), try !fields.decodeNil(forKey: .selection) {
      var values = try fields.nestedUnkeyedContainer(forKey: .selection)
      var ends: [Int] = []
      while !values.isAtEnd && ends.count < 8 { ends.append(try values.decode(Int.self)) }
      // Never turn an oversized array into a valid selection.
      if let retainedLength, ends.contains(where: { $0 < 0 || $0 > retainedLength }) {
        selection = nil
      } else {
        selection = values.isAtEnd ? ends : nil
      }
      if !values.isAtEnd { cut = true }
    } else {
      selection = nil
    }
    let flag = try fields.decodeIfPresent(Bool.self, forKey: .truncated)
    truncated = cut ? true : flag
    if cut { budget.truncated = true }
  }
}
