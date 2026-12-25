import Foundation

package struct VirtualWindowTarget: Hashable, Sendable {
  package let package: String
  package let activity: String

  package init(package: String, activity: String) {
    self.package = package
    self.activity = activity
  }

  // Android compares class names literally. Swift String equality normalizes Unicode.
  package static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.package.utf8.elementsEqual(rhs.package.utf8)
      && lhs.activity.utf8.elementsEqual(rhs.activity.utf8)
  }

  enum Failure: LocalizedError, Equatable {
    case empty, malformed
    case missing(String)
    case ambiguous(String)
    case duplicate(String)

    var errorDescription: String? {
      switch self {
      case .empty: "Specify at least one launcher."
      case .malformed: "Expected a package or a package followed by / and a full activity name."
      case .missing(let name): "Android did not list a launcher for \(name)."
      case .ambiguous(let name): "Multiple launchers for \(name). Specify package/activity."
      case .duplicate(let name): "Launcher requested twice for \(name)."
      }
    }
  }

  /// Resolve in request order. A package alone must identify one distinct launcher.
  package static func resolve(_ tokens: [String], from launchers: [Self]) throws -> [Self] {
    guard !tokens.isEmpty else { throw Failure.empty }
    let available = Set(launchers)
    let packages = Dictionary(grouping: available) { Array($0.package.utf8) }
    var requested = Set<Self>()
    return try tokens.map { token in
      let parts = token.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
      let package = String(parts[0])
      // Match the guest's Arguments.packageName.
      guard package.utf8.count <= 223, package.unicodeScalars.allSatisfy(\.isASCII),
        package.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+/#) != nil
      else { throw Failure.malformed }

      let target: Self
      if parts.count == 2 {
        target = Self(package: package, activity: String(parts[1]))
      } else {
        guard let matches = packages[Array(package.utf8)], let match = matches.first else {
          throw Failure.missing(token)
        }
        guard matches.count == 1 else { throw Failure.ambiguous(token) }
        target = match
      }
      guard validActivity(target.activity) else { throw Failure.malformed }
      guard available.contains(target) else { throw Failure.missing(token) }
      guard requested.insert(target).inserted else { throw Failure.duplicate(token) }
      return target
    }
  }

  private static func validActivity(_ name: String) -> Bool {
    let parts = name.unicodeScalars.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count > 1 else { return false }
    return parts.allSatisfy { part in
      guard let first = part.first, first == "$" || first == "_" || first.properties.isXIDStart
      else { return false }
      return part.dropFirst().allSatisfy { $0 == "$" || $0.properties.isXIDContinue }
    }
  }
}
