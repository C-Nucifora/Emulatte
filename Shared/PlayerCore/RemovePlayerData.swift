#if os(macOS)
  import Foundation

  extension PlayerData.Removal {
    package func remove(android: Bool, settings: RuntimeConfiguration) throws -> [String] {
      var tools: InstanceTools?
      return try remove(android: android, removeInstance: { entry in
        if tools == nil {
          var local = settings
          local.mode = .managed
          if let id = entry.instance { local.selection = InstanceSelection(id: id) }
          tools = try local.instanceTools()
        }
        guard let tools else { throw PlayerError("The engine is not configured.") }
        try tools.remove(entry)
      }, trash: { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
      }, clear: { id in
        let defaults = UserDefaults.standard
        defaults.removePersistentDomain(forName: id)
        guard defaults.synchronize() else {
          throw PlayerError("macOS couldn’t clear these preferences.")
        }
      }, finish: false)
    }
  }
#endif
