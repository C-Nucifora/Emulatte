import Foundation

/// The words a person reads when an instance can't start as it is.
public enum InstanceText {
  // Count extended grapheme clusters. Keep room for the ID in menus
  // and for the actions in alerts, even with records from older versions.
  static let maximumNameLength = 100
  // Joiners and emoji tags can make one character arbitrarily large.
  private static let maximumNameBytes = 1024
  private static let shownNameLength = 40
  // A single character can contain an arbitrary number of stacked accents.
  private static let maximumMarksPerCharacter = 16

  /// Never turn a proposed rename into a shorter name without asking.
  static func proposedName(_ name: String) throws -> String {
    let result = boundedName(name)
    guard !result.overflow else {
      throw PlayerError(
        "Choose a shorter name. This name is too long to store because emoji and accented letters take up extra space.")
    }
    guard !result.name.isEmpty else { throw PlayerError("Enter a name with visible characters.") }
    guard result.name.count <= maximumNameLength else {
      throw PlayerError("Choose a name with at most \(maximumNameLength) characters.")
    }
    return result.name
  }

  /// An older record may already exceed the limit. Leave it alone on disk.
  static func cleanedName(_ name: String) -> String { boundedName(name).name }

  private static func boundedName(_ name: String) -> (name: String, overflow: Bool) {
    var scalars = String.UnicodeScalarView()
    var previous: Unicode.Scalar?
    for scalar in name.unicodeScalars {
      defer { previous = scalar }
      if scalar == "\n", previous == "\r" { continue }
      if CharacterSet.newlines.contains(scalar) {
        scalars.append(" ")
        continue
      }
      switch scalar.properties.generalCategory {
      // Joiners are part of ordinary spelling and emoji. Subdivision flags
      // use tags to name the region after the flag character.
      case .format where scalar == "\u{200C}" || scalar == "\u{200D}"
        || (0xE0020...0xE007F).contains(scalar.value):
        scalars.append(scalar)
      case .control, .format: continue
      default: scalars.append(scalar)
      }
    }
    var result = String.UnicodeScalarView()
    var bytes = 0
    characters: for character in String(scalars).trimmingCharacters(in: .whitespacesAndNewlines) {
      let start = result.endIndex
      var marks = 0
      for scalar in character.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
          guard marks < maximumMarksPerCharacter else { continue }
          marks += 1
        default: break
        }
        result.append(scalar)
        bytes += scalar.utf8.count
        if bytes > maximumNameBytes {
          result.removeSubrange(start...)
          break characters
        }
      }
    }
    // Combining marks and invisible selectors alone are not a name.
    guard result.contains(where: { scalar in
      switch scalar.properties.generalCategory {
      case .format, .spaceSeparator, .nonspacingMark, .spacingMark, .enclosingMark, .unassigned: return false
      default: return !scalar.properties.isDefaultIgnorableCodePoint
      }
    }) else { return ("", bytes > maximumNameBytes) }
    return (String(result).trimmingCharacters(in: .whitespacesAndNewlines), bytes > maximumNameBytes)
  }

  static func shortName(_ name: String) -> String {
    let clean = cleanedName(name)
    guard !clean.isEmpty else { return "Android" }
    guard clean.count > shownNameLength else { return clean }
    var prefix = clean.prefix(shownNameLength - 1)
    while prefix.utf8.count + "…".utf8.count > maximumNameBytes { prefix.removeLast() }
    return prefix + "…"
  }

  /// Let the name choose its own direction without reordering the ID,
  /// version or surrounding question. Only labels get the isolates.
  static func isolatedName(_ name: String) -> String {
    isolated(shortName(name))
  }

  /// Keep the full filename visible, including its extension.
  package static func isolatedFileName(_ name: String) -> String {
    isolated(cleanedName(name))
  }

  private static func isolated(_ text: String) -> String {
    "\u{2068}\(text)\u{2069}"
  }

  /// Use the picker's fallback when a damaged folder has no readable record.
  public static func name(of folder: URL) -> String {
    let record = try? InstanceRecord.read(in: folder)
    return record?.displayName ?? "\(isolatedName("Android")) · \(folder.lastPathComponent.prefix(8))"
  }

  static let oldFolder =
    "Emulatte can’t use this folder. It has an older layout."

  package static func selectionFailure(_ failure: Error, usage: InstanceStorage?) -> String {
    let action = (failure as? PlayerError)?.offersRemoval == true
      ? "Once Android has stopped, you can also choose Move to Trash."
      : nil
    let finder = "In Android Runtime, click Manage Instances, then Show in Finder."
    return [failure.localizedDescription, spaceUsed(usage), finder, action].compactMap { $0 }.joined(separator: " ")
  }

  private static func spaceUsed(_ usage: InstanceStorage?) -> String {
    usage.map { $0.summary + "." } ?? "Emulatte couldn't measure the space this Android instance uses."
  }

  /// Even when a disk cannot be measured, the person can still decide
  /// whether to keep it or move it to the Trash.
  package static func removal(
    kind: InstanceState.Kind, usage: InstanceStorage?, contents: String? = nil, entry: InstanceEntry? = nil,
    leftover: String? = nil
  ) -> String {
    let advice: String?
    switch kind {
    case .oldLayout: advice = oldFolder
    case .damaged, .newLayout: advice = cannotStart(kind, leftover: leftover)
    default: advice = nil
    }
    let record: String?
    if let entry, entry.needsRecordSetAside {
      let reason = entry.contents == .newer
        ? newerRecord
        : "Emulatte can’t use this Android’s settings file, Instance.json."
      record = "\(reason) Emulatte will rename the file to \(InstanceRecord.setAsideName) before moving the folder."
    } else if entry?.recordFile == .setAside {
      record = recordSetAside
    } else {
      record = nil
    }
    let effects = "The folder and its data stay in the Trash until you empty it. Putting the folder back won’t restore settings, sharing permissions or app launchers."
    return [advice, record, contents, spaceUsed(usage), usage?.sharingNote, effects].compactMap { $0 }.joined(separator: " ")
  }

  package static let changedInstance = "This Android instance changed. Choose it again from the updated list."

  static let newerRecord =
    "A newer version of Emulatte wrote this Android’s settings file, Instance.json. Update Emulatte to use it."

  static let unsafeRecord =
    "Emulatte couldn’t check this Android’s settings file, Instance.json. Show the folder in the Finder and check that the file belongs to this Mac account and isn’t a link."

  static let recordSetAside =
    "Emulatte set aside this Android’s settings file. To use this Android without its old settings, move \(InstanceRecord.setAsideName) out of the folder. Camera and local network access will be off. This won’t repair damaged disks or change an older layout."

  static let recordConflict =
    "Emulatte can’t rename this Android’s settings file, Instance.json, because \(InstanceRecord.setAsideName) already exists. Check both files in the Finder."

  static let cannotSetAsideRecord =
    "Emulatte couldn’t set aside this Android’s settings file, Instance.json. The folder is still in place. Check its permissions in the Finder."

  static let cannotRestoreRecord =
    "Emulatte couldn’t move this folder to the Trash or rename its settings file from \(InstanceRecord.setAsideName) back to Instance.json. The folder is still in place. Its original settings haven’t been restored. Check both names in the Finder before starting Android."

  package static let cannotCheckRemoval =
    "Emulatte couldn’t check whether Android is using this folder, so it stayed in place. Once you’ve checked that Android has stopped and no update is running, you can move the folder to the Trash in the Finder."

  static let noDisks =
    "The engine found no Android disks in this folder. Restore the whole folder from a backup, or set up a new Android instance with an empty data disk."

  public static let engineTooOld =
    "This engine is older than this version of Emulatte and can't open its Android instances. Click Use Built-in beside Engine in Runtime. If you built the engine yourself, build it again from this version's sources."

  private static let restore =
    "Emulatte changed nothing, so no data is lost. Restore the instance's whole folder from a backup."

  package static let checkAgain = "Check Again"

  static let inUse =
    "The engine is using this Android instance. Stop Android or wait for the update to finish, then try again. After a crash, wait for the engine to stop. It may take up to 30 seconds."

  static let stillConfirming =
    "Emulatte can’t confirm the update yet. It will keep trying. You can restart Android to try again."

  static let missingData =
    "Emulatte can’t confirm this Android version because Android didn’t report reaching its data disk. Emulatte kept the previous version. Restart Android to try again, or go back to the previous version."

  static let invalidRuntime =
    "Emulatte couldn’t set up a temporary folder outside this Android instance. Restart the Mac and try again. If this happens again, choose Help > Collect Diagnostics to report it."

  static let changedFolders =
    "The Android instance or its disk folders changed. Check them in the Finder and try again."

  static let stoppedForReplacement =
    "Emulatte stopped Android. \(recovery(.replaced))"

  package static let noEngine = "The engine is not configured."
  package static let showInFinder = "Show in Finder"
  package static let useAndroid = "Use This Android"
  package static let useAndroidCommand = useAndroid + "…"

  package static func adoptionQuestion(_ name: String) -> String {
    "Use \(name) with these disk folders?"
  }

  static let adoptionFailed =
    "The engine couldn’t accept these Android disks. Check the instance folder and try again."

  package static func recovery(_ issue: InstanceRecovery, leftover: String? = nil) -> String {
    switch issue {
    case .replaced:
      "Emulatte can't tell whether these are the disks it last used. This can happen after a copy, a restore or an app update. Check the folder before you use it."
    case .leftover:
      if let leftover {
        "Emulatte can’t start this Android instance. It couldn’t tell whether it was safe to remove “\(leftover)”. Click Show in Finder to check the instance folder."
      } else {
        "Emulatte can’t start this Android instance. Click Show in Finder to check the instance folder. Leave its disk folders in place and choose Help > Collect Diagnostics… in the library."
      }
    }
  }

  static func adoption(entry: InstanceEntry, state: InstanceState, folders: [String]) -> String {
    var lines = [
      recovery(.replaced),
      "Using these disks turns off accessibility sharing for this instance. You can allow it again in Emulatte Settings.",
      "", entry.folder.path,
    ]
    if let release = entry.record?.release {
      lines.append("Current version · Android \(isolatedName(release.version))")
    } else {
      lines.append("Current Android version unknown")
    }
    if let waiting = entry.record?.waiting {
      lines.append("Waiting update · Android \(isolatedName(waiting.version))")
    } else if state.previous != nil {
      lines.append("Waiting Android version unknown")
    }
    lines.append("")
    if let current = state.current {
      for name in folders {
        if name == "disks-\(current.number)" {
          lines.append("\(name) (starts next)")
        } else if let previous = state.previous, name == "disks-\(previous.number)" {
          lines.append("\(name) (kept for going back)")
        } else {
          lines.append("\(name) (not in use)")
        }
      }
    } else {
      lines.append("The engine didn’t say which disk folders it uses.")
      lines.append(folders.joined(separator: ", "))
    }
    return lines.joined(separator: "\n")
  }

  /// Nil for a state that starts.
  public static func cannotStart(_ kind: InstanceState.Kind, leftover: String? = nil) -> String? {
    if let issue = InstanceRecovery(kind) { return recovery(issue, leftover: leftover) }
    return switch kind {
    case .none, .confirmed, .pending: nil
    case .oldLayout:
      "An earlier test version of Emulatte made this Android instance, or left files behind in its folder. No version of Emulatte opens it now, and it can't be converted. Move it to the Trash or set it aside, then set up Android again. Emulatte shows what the folder holds before it moves anything."
    case .newLayout:
      "A newer version of Emulatte made this Android instance. Update Emulatte to use it. Nothing was changed."
    case .damaged(reason: "no-manifest"):
      "This Android instance has lost instance.manifest, the file that says which of its disks to start. \(restore) Putting back the right instance.manifest alone also works."
    case .damaged(reason: "unknown-disks"):
      "This Android instance holds a disk folder that its own list doesn't account for. \(restore)"
    case .damaged(reason: "manifest"):
      "The file that says which disks this Android instance starts from is unreadable. \(restore)"
    case .damaged(reason: "disks"):
      "A disk of this Android instance is missing or has the wrong size. \(restore)"
    case .damaged:
      "The files of this Android instance don't fit together. \(restore)"
    case .other:
      "This version of Emulatte doesn't understand the state of this Android instance. Update Emulatte. Nothing was changed."
    }
  }

  /// Whether deleting is a sensible way out. It never is for a damaged instance,
  /// whose data a restored backup brings back.
  public static func offersRemoval(_ kind: InstanceState.Kind) -> Bool { kind == .oldLayout }

  /// For exit 81 from a start. Nil for another code.
  public static func refusedStart(_ refusal: EngineRefusal) -> String? {
    guard refusal.status == 81 else { return nil }
    if let issue = InstanceRecovery(refusal) { return recovery(issue) }
    switch refusal.word(of: "instance") {
    case "busy":
      return "Another engine or an update is still using this Android instance. Wait a moment and start Android again. If it stays this way, restart the Mac."
    case "old-layout": return cannotStart(.oldLayout)
    case "new-layout": return cannotStart(.newLayout)
    case "damaged": return cannotStart(.damaged(reason: nil))
    case "none":
      return "There is no Android in this instance yet. Start Android to set it up."
    default:
      return "The engine can't open this Android instance. Nothing was changed. Choose Help > Collect Diagnostics to report this."
    }
  }

  /// A start with another key or engine than the instance was made with would
  /// make Android erase its data, so the app refuses first.
  /// `canChooseKey` is false in a signed copy, which only uses its built-in key.
  public static func otherBoot(made: InstanceState.Boot, now: InstanceState.Boot, canChooseKey: Bool)
    -> String?
  {
    switch (made, now) {
    case (.orange, .orange): nil
    case (.green(let made), .green(let now)) where made == now: nil
    case (.orange, .green):
      "This instance ran without image verification, so the release engine can't open its data. Only the developer engine in a development build of Emulatte can."
    case (.green, .orange):
      "This instance needs the release engine. Choose avo-vmm and the original Android public key in Runtime."
    case (.green, .green):
      canChooseKey
        ? "This instance was made with a different Android public key. Choose the original key in Runtime."
        : "This instance was made with a different Android public key than the one in this copy of Emulatte, so this copy can't open it. Nothing was changed. A copy of Emulatte with the original key can still open it."
    }
  }
}
