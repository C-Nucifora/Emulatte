/// Android's `ApplicationInfo.category`, and what the Mac calls the same thing.
public enum AndroidCategory: Int, CaseIterable, Sendable {
  case other = -1
  case games
  case audio
  case video
  case images
  case social
  case news
  case maps
  case productivity
  case accessibility

  /// Android adds categories over time. An unknown one counts as `other`.
  public init(android value: Int) { self = Self(rawValue: value) ?? .other }

  /// The `LSApplicationCategoryType` that Finder, Spotlight and the Apps view read.
  public var macType: String {
    let name =
      switch self {
      case .games: "games"
      case .audio: "music"
      case .video: "video"
      case .images: "photography"
      case .social: "social-networking"
      case .news: "news"
      case .maps: "navigation"
      case .productivity: "productivity"
      case .accessibility, .other: "utilities"
      }
    return "public.app-category." + name
  }

  public var title: String {
    switch self {
    case .games: "Games"
    case .audio: "Music & Audio"
    case .video: "Video"
    case .images: "Photos"
    case .social: "Social"
    case .news: "News"
    case .maps: "Maps & Navigation"
    case .productivity: "Productivity"
    case .accessibility: "Accessibility"
    case .other: "Other"
    }
  }

  /// Splits `items` by category, in title order with `other` last. The order
  /// within each group is the order of `items`.
  public static func group<Item>(
    _ items: [Item], by category: (Item) -> Int
  ) -> [(category: AndroidCategory, items: [Item])] {
    Dictionary(grouping: items) { AndroidCategory(android: category($0)) }
      .sorted { left, right in
        if (left.key == .other) != (right.key == .other) { return right.key == .other }
        return left.key.title < right.key.title
      }
      .map { (category: $0.key, items: $0.value) }
  }
}
