import AppKit
import EngineClient
import FrameDisplay
import GameControls
import PlayerCore
import PlayerInput

/// The game controls of one app window.
///
/// It loads the profile of the window's Android package, gives the window's
/// events to a `ControlsSession` and passes the session's fingers on to the
/// `InputView`. The window calls in at a few points and never touches the
/// session itself.
///
/// Nothing happens before `start`. The event monitor runs only while the
/// profile has controls, so a window without a profile handles input as it
/// would without this type.
@MainActor
final class WindowControls {
  /// Whether the mapping is switched on. Each launcher has its own defaults.
  private static let enabledKey = "usesGameControls"
  /// The layout the earlier editor saved: a JSON array of keys and positions.
  private static let earlierLayoutKey = "touchBindings"

  private let input: InputView
  private let frames: FrameDisplayView
  private let control: EngineControl
  private let defaults = UserDefaults.standard
  /// One file per Android package, in Application Support.
  private let store = ProfileStore(
    folder: PlayerPaths.support.appending(path: "Controls", directoryHint: .isDirectory))
  /// Changes that a forced close left unsaved, one file per package. Android
  /// stopping must not wait for an answer, so the editor's changes are kept
  /// here and come back when the editor next opens.
  private let drafts = ProfileStore(
    folder: PlayerPaths.support.appending(path: "Controls/Drafts", directoryHint: .isDirectory),
    bundled: [:])
  /// The person was asked about unsaved changes and chose to save or discard them.
  private var isSettled = false
  private var session: ControlsSession?
  private var events: ControlsEvents?
  private var editor: ControlsEditorWindow?
  private var contacts: [Int: TouchContact] = [:]
  private var package = ""
  private var title = ""
  /// Gets a problem with the saved profile. The app still opens.
  var onError: ((any Error) -> Void)?

  /// The engine lists `motion`. Without it tilt and shake send nothing.
  var engineHasMotion = false
  /// The Game menu's Shake was used, so the monitor runs for an empty profile too.
  private var hasShaken = false

  init(input: InputView, frames: FrameDisplayView, control: EngineControl) {
    self.input = input
    self.frames = frames
    self.control = control
  }

  var hasControls: Bool { session?.profile.controls.isEmpty == false }
  /// Whether the mapping is switched on and has something to map.
  var isOn: Bool { session?.isEnabled == true && hasControls }

  /// Loads the package's profile. Call once the window knows which app it shows.
  func start(package: String, title: String) {
    guard session == nil else { return }
    self.package = package
    self.title = title
    var profile = ControlProfile(name: title)
    do {
      try adoptEarlierLayout()
      if let saved = try store.profile(for: package) { profile = saved.profile }
    } catch {
      // Saving in the editor replaces a damaged file.
      onError?(error)
    }
    guard
      let session = try? ControlsSession(
        profile: profile, width: input.sourceSize.width, height: input.sourceSize.height,
        sink: self, toggleKey: ControlsEvents.toggleKey)
    else { return }
    session.setEnabled(defaults.object(forKey: Self.enabledKey) as? Bool ?? true)
    let events = ControlsEvents(session: session, view: input)
    // The monitor sees keys before InputView can ask for a click.
    events.isAllowed = { [weak input] in input?.isFocusedForTyping == true }
    // While an Android text editor has input, the keyboard types. See `KeyOrder`.
    events.typing = { [weak input] in
      KeyOrder.Typing(
        isTypingText: input?.isTypingText == true, isComposing: input?.isComposingText == true)
    }
    input.reservePointerContact = { [weak session] in session?.reservePointerContact() ?? true }
    input.releasePointerContact = { [weak session] in session?.releasePointerContact() }
    input.onGamepadReport = { [weak self] in self?.controller($0) ?? false }
    self.session = session
    self.events = events
    watchEvents()
  }

  /// Turns the earlier editor's layout into a profile, unless the package has
  /// one. The old defaults entry stays where it is.
  private func adoptEarlierLayout() throws {
    guard try store.userProfile(for: package) == nil,
      let data = defaults.data(forKey: Self.earlierLayoutKey)
    else { return }
    let earlier = try ControlProfile(name: title, legacyData: data)
    if !earlier.controls.isEmpty { try store.save(earlier, for: package) }
  }

  /// The monitor sees every event of the window, so it runs only while there
  /// is something to map, or a shake to play.
  private func watchEvents() {
    guard let session, let events else { return }
    guard hasControls || hasShaken else { return events.stop() }
    events.start()
    // Stopping the monitor closes the session, which lets go of this sink.
    session.motionSink = self
  }

  /// Whether the Game menu's Shake can play.
  var canShake: Bool { engineHasMotion && session?.isEnabled == true }

  /// One default shake, whether or not the profile has a shake control.
  func shake() {
    guard canShake, let session else { return }
    // Motion moves on the monitor's ticks, so an empty profile needs it from here on.
    hasShaken = true
    watchEvents()
    session.shake(at: ProcessInfo.processInfo.systemUptime)
  }

  private func remember() {
    guard let session, hasControls,
      (defaults.object(forKey: Self.enabledKey) as? Bool) != session.isEnabled
    else { return }
    defaults.set(session.isEnabled, forKey: Self.enabledKey)
  }

  func toggle() {
    guard hasControls else { return }
    session?.toggleEnabled()
    remember()
  }

  /// Call after every change of the input view's source size, zero included.
  func displaySizeChanged() {
    session?.setDisplaySize(width: input.sourceSize.width, height: input.sourceSize.height)
  }

  /// Lifts every finger and frees the pointer. The backtick key may have
  /// switched the mapping since the last call, so this also saves that.
  func focusLost() {
    session?.focusLost()
    remember()
  }

  /// Opens the editor over a still of the app, or brings it forward.
  func edit() {
    if let editor { return editor.show() }
    guard let session else { return }
    session.focusLost()
    // A draft is used once. A file that cannot be read is dropped with it.
    let draft = try? drafts.userProfile(for: package)
    _ = try? drafts.delete(for: package)
    isSettled = false
    let editor = ControlsEditorWindow(
      package: package, title: title, store: store, draft: draft, preview: frames.snapshot(),
      displaySize: input.sourceSize
    ) { [weak self] profile in self?.saved(profile) }
    editor.onClose = { [weak self] in self?.editor = nil }
    self.editor = editor
    editor.show()
  }

  private func saved(_ profile: ControlProfile) {
    guard let session else { return }
    // The editor validated it before saving.
    try? session.load(profile)
    // As with the earlier editor, saving controls switches them on.
    if hasControls { session.setEnabled(true) }
    watchEvents()
    remember()
  }

  /// False when the user cancels, to keep unsaved controls.
  func confirmClose() -> Bool {
    isSettled = editor?.confirmClose() ?? true
    return isSettled
  }

  /// The window is closing. Releases everything and closes the editor unasked.
  /// If nobody was asked, because Android stopped under the editor, its unsaved
  /// changes are kept as a draft.
  func close() {
    if !isSettled, let draft = editor?.unsavedDraft { try? drafts.save(draft, for: package) }
    remember()
    events?.stop()
    events = nil
    editor?.close()
    input.onGamepadReport = nil
  }

  private func controller(_ report: GamepadReport) -> Bool {
    guard let session, let events, session.usesController else { return false }
    _ = events.controller(ControllerState(report))
    return true
  }
}

extension WindowControls: ControlsSink {
  func touchDown(contact id: Int, x: Double, y: Double) {
    contacts[id] = TouchContact(id: UInt32(id), x: x, y: y)
  }

  func touchMove(contact id: Int, x: Double, y: Double) {
    touchDown(contact: id, x: x, y: y)
  }

  func touchUp(contact id: Int, x: Double, y: Double) { contacts[id] = nil }

  func touchesDidChange() {
    input.setGameContacts(contacts.keys.sorted().compactMap { contacts[$0] })
  }
}

extension WindowControls: MotionSink {
  /// Android has one set of sensors for all its windows. The window that has
  /// the keyboard drives them, and a nil reading stands the phone upright again.
  func setMotion(_ reading: MotionReading?) {
    guard engineHasMotion else { return }
    guard let reading else { return control.post(.motionOff) }
    control.post(
      .motion(
        acceleration: reading.acceleration, gyroscope: reading.gyroscope,
        magnetic: reading.magnetic))
  }
}

extension ControllerState {
  /// The engine's report in the game controls' terms. The D-pad arrives as two axes.
  fileprivate init(_ report: GamepadReport) {
    let names: [(GamepadReport.Buttons, ControllerButton)] = [
      (.a, .a), (.b, .b), (.x, .x), (.y, .y), (.leftShoulder, .leftShoulder),
      (.rightShoulder, .rightShoulder), (.leftStick, .leftStick), (.rightStick, .rightStick),
      (.start, .start), (.select, .select), (.mode, .mode),
    ]
    self.init(
      buttons: Set(names.filter { report.buttons.contains($0.0) }.map(\.1)),
      leftX: Double(report.leftX), leftY: Double(report.leftY),
      rightX: Double(report.rightX), rightY: Double(report.rightY),
      leftTrigger: Double(report.leftTrigger), rightTrigger: Double(report.rightTrigger))
    if report.hatX < 0 { buttons.insert(.dpadLeft) }
    if report.hatX > 0 { buttons.insert(.dpadRight) }
    if report.hatY < 0 { buttons.insert(.dpadUp) }
    if report.hatY > 0 { buttons.insert(.dpadDown) }
  }
}
