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
    snapping.enabled.toggle()
    snap.state = snapping.enabled ? .on : .off
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    snap.state = snapping.enabled ? .on : .off
    align.submenu = nil
    align.isEnabled = false
    guard let editor, let moving = editor.selected,
      moving.alignmentCenter(aspect: editor.aspect) != nil
    else { return }

    let controls = editor.draft.controls.filter { $0.alignmentCenter(aspect: editor.aspect) != nil }
    guard controls.count > 1 else { return }
    let names = controls.map { ControlsEditorNames.handle(.body, of: $0) }
    let titles = controls.indices.map { index in
      let name = names[index]
      guard names.firstIndex(of: name) != names.lastIndex(of: name),
        let point = controls[index].alignmentCenter(aspect: editor.aspect)
      else { return name }
      return "\(name) (\(ControlsEditorNames.position(point)))"
    }
    let axes = NSMenu(title: align.title)
    for axis in ControlAxis.allCases {
      let title = axis == .row ? "Match Row With" : "Match Column With"
      let choices = NSMenu(title: title)
      for index in controls.indices where controls[index].id != moving.id {
        var label = titles[index]
        if titles.firstIndex(of: label) != titles.lastIndex(of: label) {
          label += " — \(index + 1)"
        }
        let item = choices.addItem(
          withTitle: label, action: #selector(match(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = ControlGuide(axis, reference: controls[index].id)
      }
      axes.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = choices
    }
    align.submenu = axes
    align.isEnabled = true
  }

  @objc private func match(_ item: NSMenuItem) {
    guard let guide = item.representedObject as? ControlGuide else { return }
    editor?.align(guide)
  }
}
