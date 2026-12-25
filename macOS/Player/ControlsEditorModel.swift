import AppKit
import GameControls
import Observation
import UniformTypeIdentifiers

/// The list of bindings that is waiting for a key.
struct ControlsEditorSlot: Hashable {
  let control: String
  let role: BindingRole
}

/// The state of one editor: the draft, its history and the selection.
@MainActor
@Observable
final class ControlsEditorModel {
  let preview: NSImage?
  let displaySize: CGSize
  let toggleKey: UInt16
  private let package: String
  private let store: ProfileStore
  private let onSaved: (ControlProfile) -> Void
  @ObservationIgnored weak var window: NSWindow?

  private(set) var history: ProfileHistory
  var selection: String? {
    didSet { if selection != oldValue { stopCapture() } }
  }
  private(set) var slot: ControlsEditorSlot?
  private(set) var message: String?
  /// Whether the package has a profile of its own on disk.
  private(set) var isStored = false
  @ObservationIgnored private var dragOrigin: Control?
  @ObservationIgnored private var monitor: Any?

  init(
    package: String, title: String, store: ProfileStore, draft: ControlProfile? = nil,
    preview: NSImage?, displaySize: CGSize, toggleKey: UInt16,
    onSaved: @escaping (ControlProfile) -> Void
  ) {
    self.package = package
    self.store = store
    self.preview = preview
    self.displaySize = displaySize
    self.toggleKey = toggleKey
    self.onSaved = onSaved
    var profile = ControlProfile(name: title)
    var found = false
    var problem: String?
    do {
      if let resolved = try store.profile(for: package) {
        profile = resolved.profile
        found = resolved.origin == .user
      }
    } catch {
      problem = "\(error.localizedDescription) Saving replaces a damaged file."
    }
    var history = ProfileHistory(profile)
    // Changes that Android's stop left unsaved come back as changes, to save or revert.
    if let draft { history.change(to: draft) }
    self.history = history
    isStored = found
    message =
      problem
      ?? (history.hasUnsavedChanges
        ? "Your unsaved changes from last time are back. Save or revert them." : nil)
  }

  var draft: ControlProfile { history.current }
  var selected: Control? { draft.controls.first { $0.id == selection } }
  var warnings: [ProfileWarning] { draft.warnings(toggleKey: toggleKey) }
  var hasUnsavedChanges: Bool { history.hasUnsavedChanges }
  var canSave: Bool { hasUnsavedChanges || !isStored }

  /// The display's width divided by its height.
  var aspect: Double {
    for size in [displaySize, preview?.size ?? .zero] where size.width > 0 && size.height > 0 {
      return size.width / size.height
    }
    return 16 / 9
  }

  // MARK: - Editing

  func update(_ control: Control, merging key: String? = nil) {
    var next = draft
    guard let index = next.controls.firstIndex(where: { $0.id == control.id }) else { return }
    next.controls[index] = control
    history.change(to: next, merging: key)
  }

  func endMerge() { history.endMerge() }

  func canAdd(_ type: ControlType) -> Bool {
    if type == .tilt { return !draft.controls.contains { $0.type == .tilt } }
    return type != .mouseLook || !draft.hasMouseLook
  }

  func add(_ type: ControlType) {
    guard canAdd(type) else { return }
    let id = draft.unusedID(prefix: type.rawValue)
    // Steps new controls apart so they do not hide each other.
    let offset = Double(draft.controls.count % 6) * 0.07
    var next = draft
    next.controls.append(
      Control.make(type, id: id, at: ControlPoint(x: 0.3 + offset, y: 0.35 + offset)))
    history.change(to: next)
    selection = id
  }

  func deleteSelected() {
    guard let selection else { return }
    var next = draft
    next.controls.removeAll { $0.id == selection }
    history.change(to: next)
    self.selection = nil
  }

  func drag(_ id: String, _ handle: ControlHandle, by translation: CGSize, in picture: CGSize) {
    if dragOrigin?.id != id {
      selection = id
      dragOrigin = draft.controls.first { $0.id == id }
      history.endMerge()
    }
    // A click that wobbles must not move a control.
    guard let origin = dragOrigin, picture.width > 0, picture.height > 0,
      hypot(translation.width, translation.height) >= 3 || draft.controls.first(where: {
        $0.id == id
      }) != origin,
      let start = origin.handles(aspect: aspect).first(where: { $0.0 == handle })?.1
    else { return }
    var control = origin
    control.drag(
      handle,
      to: ControlPoint(
        x: start.x + translation.width / picture.width,
        y: start.y + translation.height / picture.height),
      aspect: aspect)
    update(control, merging: "drag")
  }

  func endDrag() {
    dragOrigin = nil
    history.endMerge()
  }

  func undo() {
    stopCapture()
    history.undo()
    dropStaleSelection()
  }

  func redo() {
    stopCapture()
    history.redo()
    dropStaleSelection()
  }

  func revert() {
    stopCapture()
    history.revert()
    dropStaleSelection()
  }

  func apply(_ preset: ControlPresets.Preset) {
    history.change(to: preset.profile)
    selection = nil
  }

  private func dropStaleSelection() {
    if selected == nil { selection = nil }
  }

  // MARK: - Files

  @discardableResult
  func save() -> Bool {
    do {
      try store.save(draft, for: package)
    } catch {
      message = error.localizedDescription
      return false
    }
    history.markSaved()
    isStored = true
    message = nil
    onSaved(draft)
    return true
  }

  func importFile() {
    stopCapture()
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = false
    panel.message = "Choose a game controls profile."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      history.change(to: try ProfileStore.read(from: url))
      selection = nil
      message = "Imported. Save to keep it."
    } catch {
      message = error.localizedDescription
    }
  }

  func exportFile() {
    stopCapture()
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "\(package).json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try ProfileStore.write(draft, to: url)
      message = nil
    } catch {
      message = error.localizedDescription
    }
  }

  // MARK: - Bindings

  func add(_ binding: InputBinding, to slot: ControlsEditorSlot) {
    guard var control = draft.controls.first(where: { $0.id == slot.control }) else { return }
    var list = control.bindings(for: slot.role)
    guard !list.contains(binding) else { return }
    list.append(binding)
    control.setBindings(list, for: slot.role)
    update(control)
  }

  func remove(_ binding: InputBinding, from slot: ControlsEditorSlot) {
    guard var control = draft.controls.first(where: { $0.id == slot.control }) else { return }
    control.setBindings(control.bindings(for: slot.role).filter { $0 != binding }, for: slot.role)
    update(control)
  }

  /// Takes the next key press as a binding for `slot`.
  func capture(_ slot: ControlsEditorSlot) {
    stopCapture()
    self.slot = slot
    message = "Press a key. Esc cancels."
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) {
      [weak self] event in
      guard let self else { return event }
      return self.take(event)
    }
  }

  func stopCapture() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if slot != nil {
      slot = nil
      message = nil
    }
  }

  private func take(_ event: NSEvent) -> NSEvent? {
    guard let slot else { return event }
    if let window, event.window !== window { return event }
    // Shortcuts such as Command-W keep working.
    guard !event.modifierFlags.contains(.command) else { return event }
    let code = event.keyCode
    if event.type == .flagsChanged {
      let flag: NSEvent.ModifierFlags
      switch code {
      case 56, 60: flag = .shift
      case 58, 61: flag = .option
      case 59, 62: flag = .control
      case 63: flag = .function
      default: return event
      }
      // Releases are not new bindings.
      guard event.modifierFlags.contains(flag) else { return event }
    } else {
      if event.isARepeat { return nil }
      if code == 53 {
        stopCapture()
        return nil
      }
    }
    if code == toggleKey {
      message = "That key switches game controls off and on. Press another."
      return nil
    }
    stopCapture()
    add(.key(code), to: slot)
    return nil
  }
}
