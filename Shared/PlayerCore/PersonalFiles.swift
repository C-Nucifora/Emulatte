#if os(macOS)
  import CryptoKit
  import Foundation

  extension PlayerData {
    // An export can have exactly the same bytes and name as a working profile.
    // Only when a save or share panel points inside app storage, remember which
    // removal candidates overlap it. No bookmark, readable path or file contents.
    private static func exclusion(_ url: URL) -> String {
      let path = url.path.precomposedStringWithCanonicalMapping.lowercased()
      return Data(SHA256.hash(data: Data(path.utf8))).base64EncodedString()
    }

    private func managed(_ target: URL) -> Bool {
      let path = target.path.lowercased()
      for root in [support, launchers] {
        if path == root.path.lowercased() || path.hasPrefix(root.path.lowercased() + "/") { return true }
      }
      for kind in Domain.allCases {
        let prefix = kind.folder(library).path.lowercased() + "/"
        guard path.hasPrefix(prefix),
          let name = path.dropFirst(prefix.count).split(separator: "/").first,
          kind.suffix.isEmpty || name.hasSuffix(kind.suffix.lowercased())
        else { continue }
        let id = String(name.dropLast(kind.suffix.count))
        return id == PlayerPaths.identifier || Self.isLauncherID(id)
      }
      let prefix = temporary.path.lowercased() + "/"
      guard path.hasPrefix(prefix),
        let part = path.dropFirst(prefix.count).split(separator: "/").first else { return false }
      return Scratch.allCases.contains { $0.owns(String(part)) } || part.hasPrefix(Self.runtimePrefix)
    }

    package func protect(_ url: URL) {
      let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
      var target = parent.appending(component: url.lastPathComponent)
      guard managed(target) else { return }
      let preferences = Bundle.main.bundleIdentifier == PlayerPaths.identifier
        ? UserDefaults.standard : UserDefaults(suiteName: PlayerPaths.identifier)
      guard let defaults = preferences else { return }
      defaults.set(true, forKey: "saved." + Self.exclusion(target))
      while managed(target) {
        defaults.set(true, forKey: "containsSaved." + Self.exclusion(target))
        target.deleteLastPathComponent()
      }
    }

    package func removalPreview() throws -> Removal {
      let defaults = UserDefaults.standard
      return try preview { item in
        if defaults.bool(forKey: "containsSaved." + Self.exclusion(item)) { return true }
        var parent = item.deletingLastPathComponent()
        while managed(parent) {
          if defaults.bool(forKey: "saved." + Self.exclusion(parent)) { return true }
          parent.deleteLastPathComponent()
        }
        return false
      }
    }
  }
#endif
