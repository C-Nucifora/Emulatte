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
  public let children: [Int]
  public let label, value, hint, state, help: String?
  public let error, roleDescription: String?
  public let labeledBy: Int?
  public let links: [Link]?
  public let heading, truncated: Bool?
  public let paneTitle, containerTitle: String?
  public let focused, selected, password, expanded: Bool?
  public let checked: Int?
  public let range: Range?
  public let rows, columns, row, column, rowSpan, columnSpan: Int?
  public let selection: [Int]?
  public let live: String?
  public let actions: [GuestAccessibilityAction]?
  private let enabled: Bool?
  public var isEnabled: Bool { enabled ?? true }

  // Bound both snapshot comparisons and action lookup before sorting or validating spans.
  package var linkSpans: ArraySlice<Link> { (links ?? []).prefix(1024) }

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

public struct GuestAccessibilitySnapshot: Decodable, Sendable {
  public let seq: Int
  public let roots: [Int]
  public let focus: Int?
  public let truncated: Bool
  public let nodes: [GuestAccessibilityNode]
}
