import AppKit
import CoreGraphics
import PlayerCore
import GameControls
import Observation
import PlayerInput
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
  var canvas: ControlCanvas
  private var pictureInPoints = CGSize.zero
  let availability: PlacementAvailability
  var hasEditorSheet = false
  var canPlace: Bool {
    availability.allows(draft, busy: hasEditorSheet || recording != nil || document.pending != nil)
  }
  var placementTarget: PlacementTarget?
  @ObservationIgnored var markerSizes: [PlacementTarget: CGSize] = [:]
  @ObservationIgnored var placeInGame: (() -> Void)?
  let toggleKey: UInt16
  let document: ProfileDocument
  private let onSaved: @MainActor (ControlProfile, Bool) -> Void
  @ObservationIgnored weak var window: NSWindow?

  @ObservationIgnored weak var input: InputView?
  var recording: MacroRecording?

  var selection: String? {
    didSet {
      if selection != oldValue {
        stopCapture()
        endDrag()
      }
    }
  }
  private(set) var slot: ControlsEditorSlot?
  @ObservationIgnored private var dragOrigin: GameControls.Control?
  @ObservationIgnored private var monitor: Any?
  private let snapping: ControlsSnapping
  private(set) var guides: [ControlGuide] = []
  private(set) var alignmentProblem: String?
  @ObservationIgnored private var dismissGuide: Task<Void, Never>?
  @ObservationIgnored var announceAlignment: @MainActor (String) -> Void = { message in
    guard let window = NSApp.keyWindow else { return }
    NSAccessibility.post(
      element: window, notification: .announcementRequested,
      userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
  }

  init(
    document: ProfileDocument, displaySize: CGSize, toggleKey: UInt16,
    availability: PlacementAvailability, snapping: ControlsSnapping = .shared,
    onSaved: @escaping @MainActor (ControlProfile, Bool) -> Void
  ) {
    self.snapping = snapping
    self.availability = availability
    self.document = document
    canvas = ControlCanvas(displaySize: displaySize)
    self.toggleKey = toggleKey
    self.onSaved = onSaved
  }

  var draft: ControlProfile { document.history.current }
  var selected: GameControls.Control? { draft.controls.first { $0.id == selection } }
  var warnings: [ProfileWarning] { draft.warnings(toggleKey: toggleKey) }

  /// The display's width divided by its height.
  var aspect: Double { canvas.aspect }

  func fit(_ control: GameControls.Control) -> ControlFit {
    ControlFit(control, aspect: aspect, displayed: pictureInPoints)
  }

  func followPicture(_ size: CGSize, displayed: CGSize) {
    guard size.width > 0, size.height > 0 else { return }
    if displayed != pictureInPoints { pictureInPoints = displayed }
    let picture = ControlCanvas(displaySize: size)
    guard picture.aspect != aspect else { return }
    endDrag()
    canvas = picture
  }

  // MARK: - Editing

  func update(_ control: GameControls.Control, merging key: String? = nil) {
    var next = draft
    guard let index = next.controls.firstIndex(where: { $0.id == control.id }) else { return }
    if key != "drag" { clearGuides() }
    next.controls[index] = control
    document.history.change(to: next, merging: key)
  }

  func endMerge() { document.history.endMerge() }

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
      GameControls.Control.make(type, id: id, at: ControlPoint(x: 0.3 + offset, y: 0.35 + offset)))
    document.history.change(to: next)
    selection = id
  }

  func deleteSelected() {
    guard let selection else { return }
    var next = draft
    next.controls.removeAll { $0.id == selection }
    document.history.change(to: next)
    self.selection = nil
  }

  func select(_ target: PlacementTarget?) {
    placementTarget = target
    selection = target?.id
  }

  func drag(
    _ id: String, _ handle: GameControls.ControlHandle, by translation: CGSize, in picture: CGSize,
    option: Bool
  ) {
    if dragOrigin?.id != id {
      if window?.isKeyWindow == true { window?.makeFirstResponder(nil) }
      endDrag()
      selection = id
      dragOrigin = draft.controls.first { $0.id == id }
    }
    // A click that wobbles must not move a control.
    guard let origin = dragOrigin, picture.width > 0, picture.height > 0,
      hypot(translation.width, translation.height) >= 3 || draft.controls.first(where: {
        $0.id == id
      }) != origin
    else { return }
    let result = ControlPlacement(size: picture, aspect: aspect).dragging(
      origin, handle, by: translation, in: draft, snapping: snapping.enabled, option: option,
      keeping: guides)
    update(result.control, merging: "drag")
    showMatches(result.guides)
  }

  func endDrag() {
    clearGuides()
    dragOrigin = nil
    document.history.endMerge()
  }

  func align(_ guide: ControlGuide) {
    guard let moving = selected, let other = draft.controls.first(where: { $0.id == guide.reference }),
      moving.id != other.id, moving.alignmentCenter(aspect: aspect) != nil,
      other.alignmentCenter(aspect: aspect) != nil
    else { return }
    stopCapture()
    endDrag()
    if let result = moving.aligned(guide.axis, with: other, aspect: aspect) {
      update(result)
      showMatches([guide])
    } else {
      let name = ControlsEditorNames.handle(.body, of: moving)
      let reference = ControlsEditorNames.handle(.body, of: other)
      let message = guide.axis == .row
        ? "\(name) can’t fit on \(reference)’s row" : "\(name) can’t fit on \(reference)’s column"
      alignmentProblem = message
      announceAlignment(message)
    }
    let duration: Duration = alignmentProblem == nil ? .milliseconds(1200) : .seconds(3)
    dismissGuide = Task { [weak self] in
      try? await Task.sleep(for: duration)
      if !Task.isCancelled { self?.clearGuides() }
    }
  }

  private func showMatches(_ matches: [ControlGuide]) {
    guard matches != guides, let selected else { return }
    let entered = matches.filter { !guides.contains($0) }
    guides = matches
    let name = ControlsEditorNames.handle(.body, of: selected)
    let messages = entered.compactMap { guide -> String? in
      guard let other = draft.controls.first(where: { $0.id == guide.reference }) else { return nil }
      let reference = ControlsEditorNames.handle(.body, of: other)
      return guide.axis == .row
        ? "\(name), same row as \(reference)" : "\(name), same column as \(reference)"
    }
    if !messages.isEmpty { announceAlignment(messages.joined(separator: ". ")) }
  }

  private func clearGuides() {
    dismissGuide?.cancel()
    dismissGuide = nil
    guides = []
    alignmentProblem = nil
  }

  func undo() {
    endDrag()
    stopCapture()
    document.history.undo()
    dropStaleSelection()
  }

  func redo() {
    endDrag()
    stopCapture()
    document.history.redo()
    dropStaleSelection()
  }

  func revert() {
    stopCapture()
    selection = nil
    document.revert()
  }

  var engineHasMotion = false
  var startingLayouts: [ControlPresets.Preset] {
    ControlPresets.available(hasMotion: engineHasMotion)
  }

  func applyStartingLayout(_ layout: ControlPresets.Preset) {
    guard document.pending == nil, recording == nil,
      startingLayouts.contains(where: { $0.id == layout.id })
    else { return }
    stopCapture()
    endDrag()
    // A covered game can retain its last picture while sourceSize is zero.
    if let input { followPicture(input.pictureSize, displayed: input.pictureRect.size) }
    document.history.change(to: layout.profile(aspect: aspect))
    select(nil)
  }

  private func dropStaleSelection() {
    if selected == nil { selection = nil }
  }

  // MARK: - Files

  func save(placing: Bool = false) {
    stopCapture()
    document.save { [onSaved] profile in onSaved(profile, placing) }
  }

  func importFile() {
    stopCapture()
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = false
    panel.message = "Choose a game controls profile."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    selection = nil
    document.importProfile(from: url)
  }

  func exportFile() {
    stopCapture()
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "\(document.files.package).json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    PlayerData.current.protect(url)
    document.exportProfile(to: url)
  }

  func recover(_ draft: ProfileFiles.RecoveredDraft) {
    stopCapture()
    selection = nil
    document.recover(draft)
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
    document.message = "Press a key. Esc cancels."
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
      document.message = nil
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
      document.message = "That key switches game controls off and on. Press another."
      return nil
    }
    stopCapture()
    add(.key(code), to: slot)
    return nil
  }
}
