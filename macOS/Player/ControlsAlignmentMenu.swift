import AppKit
import GameControls
import PlayerCore

/// Every Android app has a separate bundle. Read the library's preference
/// whenever the menu opens or the pointer moves, including in other launchers.
@MainActor
struct ControlsSnapping {
  static let shared = ControlsSnapping(
    defaults: UserDefaults(suiteName: PlayerPaths.identifier) ?? .standard)
  let defaults: UserDefaults
  private static let key = "SnapToControls"

  var enabled: Bool {
    get { defaults.object(forKey: Self.key) as? Bool ?? true }
    nonmutating set { defaults.set(newValue, forKey: Self.key) }
  }
}

@MainActor
final class ControlsAlignmentMenu: NSObject, NSMenuDelegate {
  private let snapping: ControlsSnapping
  private let align = NSMenuItem(title: "Align Controls", action: nil, keyEquivalent: "")
  private let axes = NSMenu(title: "Align Controls")
  private let choices: [(ControlAxis, NSMenu)] = [
    (.row, NSMenu(title: "Match Row With")),
    (.column, NSMenu(title: "Match Column With")),
  ]
  private let snap = NSMenuItem(title: "Snap to Controls", action: nil, keyEquivalent: "")
  private let currentWindow: @MainActor () -> NSWindow?

  init(
    snapping: ControlsSnapping = .shared,
    currentWindow: @escaping @MainActor () -> NSWindow? = { NSApp.keyWindow }
  ) {
    self.snapping = snapping
    self.currentWindow = currentWindow
  }

  func install(in game: NSMenu) {
    game.delegate = self
    snap.target = self
    snap.action = #selector(toggleSnapping)
    game.addItem(snap)
    for (_, menu) in choices {
      axes.addItem(withTitle: menu.title, action: nil, keyEquivalent: "").submenu = menu
    }
    game.addItem(align)
  }

  private var editor: ControlsEditorModel? {
    guard let window = currentWindow(), window.attachedSheet == nil else { return nil }
    let model =
      (window as? ControlsProfileWindow)?.editor
      ?? (window.firstResponder as? ControlsPlacementView)?.model
    guard let model, !model.hasEditorSheet, model.recording == nil, model.document.pending == nil
    else { return nil }
    return model
  }

  @objc private func toggleSnapping() {
    // Another launcher can write the preference while this menu is open.
    let enabled = snap.state != .on
    snapping.enabled = enabled
    snap.state = enabled ? .on : .off
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    snap.state = snapping.enabled ? .on : .off
    let targets = alignmentTargets()
    // AppKit and Accessibility can still be tracking the same menu items.
    for (axis, submenu) in choices {
      while submenu.numberOfItems > targets.count {
        submenu.removeItem(at: submenu.numberOfItems - 1)
      }
      let existing = submenu.items
      for (index, target) in targets.enumerated() {
        let item: NSMenuItem
        if index < existing.count {
          item = existing[index]
          if item.title != target.title { item.title = target.title }
        } else {
          item = submenu.addItem(
            withTitle: target.title, action: #selector(match(_:)), keyEquivalent: "")
          item.target = self
        }
        let guide = ControlGuide(axis, reference: target.id)
        if item.representedObject as? ControlGuide != guide { item.representedObject = guide }
      }
    }
    if targets.isEmpty {
      align.submenu = nil
    } else if align.submenu == nil {
      align.submenu = axes
    }
    align.isEnabled = !targets.isEmpty
  }

  private func alignmentTargets() -> [(id: String, title: String)] {
    guard let editor, let moving = editor.selected,
      moving.alignmentCenter(aspect: editor.aspect) != nil
    else { return [] }

    let controls = editor.draft.controls.filter { $0.alignmentCenter(aspect: editor.aspect) != nil }
    let names = controls.map { ControlsEditorNames.handle(.body, of: $0) }
    let counts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
    var targets: [(id: String, title: String)] = []
    for (index, control) in controls.enumerated() where control.id != moving.id {
      var title = names[index]
      if counts[title, default: 0] > 1, let point = control.alignmentCenter(aspect: editor.aspect) {
        title += " (\(ControlsEditorNames.position(point)))"
      }
      targets.append((control.id, title))
    }

    // Rounded positions can be identical. Number only those menu entries.
    let collisions = Dictionary(grouping: targets, by: { $0.title }).mapValues(\.count)
    var numbers: [String: Int] = [:]
    for index in targets.indices {
      let title = targets[index].title
      if collisions[title, default: 0] > 1 {
        numbers[title, default: 0] += 1
        targets[index].title += " [\(numbers[title, default: 0])]"
      }
    }
    return targets
  }

  @objc private func match(_ item: NSMenuItem) {
    guard let guide = item.representedObject as? ControlGuide else { return }
    editor?.align(guide)
  }
}
