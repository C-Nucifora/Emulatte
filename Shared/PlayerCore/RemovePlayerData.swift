#if os(macOS)
  import Foundation

  extension PlayerData.Removal {
    package func remove(
      android: Bool, settings: RuntimeConfiguration, confirmed: [URL: InstanceState]
    ) throws -> (remaining: [String], lock: SessionLock) {
      let (current, lock) = try confirm { try paths.removalPreview() }
      defer { withExtendedLifetime(lock) {} }
      var tools: InstanceTools?
      let remaining = try current.remove(android: android, holding: lock, confirmed: confirmed, checkInstance: { entry in
        if tools == nil {
          var local = settings
          local.mode = .managed
          tools = try local.removalTools()
        }
        guard let tools else { throw PlayerError("The engine is not configured.") }
        return try tools.checkRemoval(entry)
      }, removeInstance: { entry, state, manager in
        guard let tools else { throw PlayerError("The engine is not configured.") }
        try tools.remove(entry, confirmed: state, holding: manager)
      }, trash: { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
      }, clear: { id in
        try current.clearPreferences(id)
      }, finish: false)
      return (remaining, lock)
    }
  }
#endif
