#if os(macOS)
  import Foundation

  extension PlayerData.Removal {
    package func remove(
      android: Bool, settings: RuntimeConfiguration
    ) throws -> (remaining: [String], lock: SessionLock) {
      let lock = try confirm { try paths.removalPreview() }
      defer { withExtendedLifetime(lock) {} }
      var tools: InstanceTools?
      let remaining = try remove(android: android, checkInstance: { entry in
        if tools == nil {
          var local = settings
          local.mode = .managed
          local.selection = InstanceSelection(id: entry.originalID)
          tools = try local.instanceTools()
        }
        guard let tools else { throw PlayerError("The engine is not configured.") }
        _ = try tools.checkRemoval(entry)
      }, removeInstance: { entry in
        guard let tools else { throw PlayerError("The engine is not configured.") }
        try tools.remove(entry)
      }, trash: { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
      }, clear: { id in
        try clearPreferences(id)
      }, finish: false)
      return (remaining, lock)
    }
  }
#endif
