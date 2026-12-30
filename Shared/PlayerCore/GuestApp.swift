import AppLaunchers
import Foundation

public struct GuestApp: Codable, Hashable, Identifiable, Sendable {
  public let package: String
  /// The full class name, however Android spells it.
  public let activity: String
  public let label: String
  /// Android's `ApplicationInfo.category`, or -1 if the app declares none.
  public let category: Int
  /// Empty if the package has no version name.
  public let versionName: String
  /// Zero if an older guest did not send one.
  public let versionCode: Int64
  /// Older guests do not distinguish built-in apps.
  public let system: Bool?
  public let id: LauncherComponent

  private enum CodingKeys: String, CodingKey {
    case package, activity, label, category, versionName, versionCode, system
  }

  public init(
    package: String, activity: String, label: String, category: Int = -1,
    versionName: String = "", versionCode: Int64 = 0, system: Bool? = nil
  ) {
    id = LauncherComponent(package: package, activity: activity)
    self.package = id.package
    self.activity = id.activity
    self.label = label
    self.category = category
    self.versionName = versionName
    self.versionCode = versionCode
    self.system = system
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      package: try values.decode(String.self, forKey: .package),
      activity: try values.decode(String.self, forKey: .activity),
      label: try values.decode(String.self, forKey: .label),
      category: try values.decodeIfPresent(Int.self, forKey: .category) ?? -1,
      versionName: try values.decodeIfPresent(String.self, forKey: .versionName) ?? "",
      versionCode: try values.decodeIfPresent(Int64.self, forKey: .versionCode) ?? 0,
      system: try values.decodeIfPresent(Bool.self, forKey: .system))
  }

  package static func inLibraryOrder(_ lhs: Self, _ rhs: Self) -> Bool {
    switch lhs.label.localizedStandardCompare(rhs.label) {
    case .orderedAscending: true
    case .orderedDescending: false
    case .orderedSame: lhs.id.text.utf8.lexicographicallyPrecedes(rhs.id.text.utf8)
    }
  }

  package func matchesLibrarySearch(_ search: String) -> Bool {
    search.isEmpty || label.localizedCaseInsensitiveContains(search)
      || package.localizedCaseInsensitiveContains(search)
      || AndroidCategory(android: category).title.localizedCaseInsensitiveContains(search)
  }

  /// The view clears this ID only if it is still selected when the change arrives.
  package static func hiddenSelection(_ selection: ID?, in apps: [Self], search: String) -> ID? {
    guard let selection else { return nil }
    return apps.contains { $0.id == selection && $0.matchesLibrarySearch(search) } ? nil : selection
  }

  /// Keep the first entry for each component in the order Android sent it.
  package static func distinctComponents(in apps: [Self]) -> [Self] {
    var seen = Set<ID>()
    return apps.filter { seen.insert($0.id).inserted }
  }
}
