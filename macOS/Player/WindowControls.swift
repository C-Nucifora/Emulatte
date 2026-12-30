import AppKit
import CoreGraphics
import EngineClient
import GameControls
import PlayerCore
import PlayerInput
import PlayerWindows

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
  private let input: InputView
  private let control: EngineControl
  private let defaults = UserDefaults.standard
  private let draftRecovery = RecoveredSettings.ControlDrafts(in: PlayerPaths.support)
  private var files: ProfileFiles?
  private var loading: Task<Void, Never>?
  private var importFailed = false
  private var opening: Task<Void, Never>?
  private var session: ControlsSession?
  private var events: ControlsEvents?
  private var editor: ControlsEditorWindow?
  var editorIsFrontmost: Bool { editor != nil && NSApp.keyWindow is ControlsProfileWindow }
  var placement: ControlsPlacementView? { editor?.placement }
  var mode: GameInputMode { placement == nil ? .play : .place }
  let availability = PlacementAvailability()
  var canPlace: Bool {
    editor?.canPlace ?? availability.allows(session?.profile, busy: opening != nil)
  }
  var placementChanged: (() -> Void)?
  func alignPlacement() { editor?.alignPlacement() }

  private let touches: GameTouches
  /// Gets a problem with the saved profile. The app still opens.
  var onError: ((any Error) -> Void)?

  /// The engine lists `motion`. Without it tilt and shake send nothing.
  var engineHasMotion = false {
    didSet { editor?.setMotionSupport(engineHasMotion) }
  }
  /// The Game menu's Shake was used, so the monitor runs for an empty profile too.
  private var hasShaken = false

  init(input: InputView, control: EngineControl) {
    self.input = input
    self.control = control
    touches = GameTouches(send: input.setGameContacts)
  }

  var hasControls: Bool { session?.profile.controls.isEmpty == false }
  /// Whether the mapping is switched on and has something to map.
  var isOn: Bool { session?.isEnabled == true && hasControls }

  /// Loads the package's profile. Call once the window knows which app it shows.
  func start(package: String, title: String) {
    guard files == nil else { return }
    let root = PlayerPaths.support
    var profiles = ProfileStore(folder: WindowStateKeys.controls(in: root))
    profiles.recoverOversized = { url, package, replace in
      try RecoveredSettings.withUserAction {
        try RecoveredSettings.moveLargeFile(
          url, record: "Controls." + package, support: root, replace: replace)
      }
    }
    let files = ProfileFiles(
      package: package, title: title,
      profiles: profiles,
      drafts: ProfileStore(folder: WindowStateKeys.drafts(in: root), bundled: [:]),
      recovery: draftRecovery)
    self.files = files
    let legacyData = defaults.data(forKey: WindowStateKeys.legacyBindings)
    loading = Task { [weak self] in
      defer { self?.loading = nil }
      do {
        let profile = try await files.load(legacyData: legacyData)
        if !Task.isCancelled { self?.startSession(profile) }
      } catch {
        guard !Task.isCancelled else { return }
        self?.startSession(ControlProfile(name: title))
        if error is ProfileFiles.LegacyImportFailure {
          self?.importFailed = true
          self?.onError?(PlayerError(
            "Emulatte couldn’t import your previous game controls. Choose Game > Edit Game Controls… to set up new ones."))
        } else {
          self?.onError?(error)
        }
      }
    }
  }

  private func startSession(_ profile: ControlProfile) {
    guard
      let session = try? ControlsSession(
        profile: profile, width: input.sourceSize.width, height: input.sourceSize.height,
        sink: touches, toggleKey: ControlsEvents.toggleKey)
    else { return }
    session.setEnabled(defaults.object(forKey: WindowStateKeys.usesGameControls) as? Bool ?? true)
    let events = ControlsEvents(session: session, view: input)
    // The monitor sees keys before InputView can ask for a click.
    events.isAllowed = { [weak self] in
      // Mouse-look and bound clicks must leave the pointer free for recording.
      guard let self else { return false }
      return mode.acceptsMapping(focused: input.isFocusedForTyping, recording: editor?.recording != nil)
    }
    // While an Android text editor has input, the keyboard types. See `KeyOrder`.
    events.typing = { [weak input] in
      KeyOrder.Typing(
        isTypingText: input?.isTypingText == true, isComposing: input?.isComposingText == true)
    }
    input.reservePointerContact = { [weak session] in session?.reservePointerContact() ?? true }
    input.releasePointerContact = { [weak session] in session?.releasePointerContact() }
    input.gameKeys = { [weak events] in events?.usedKeys ?? [] }
    input.onGamepadReport = { [weak self] in self?.controller($0) ?? false }
    session.onControllerReset = { [weak input] in input?.resetGamepad(mappedTriggerRelease: $0) }
    self.session = session
    self.events = events
    watchEvents()
  }

  /// The monitor sees every event of the window, so it runs only while there
  /// is something to map, or a shake to play.
  private func watchEvents() {
    guard let session, let events else { return }
    guard hasControls || hasShaken else { return events.stop() }
    events.start()
    // Stopping the monitor closes the session and disconnects these handlers.
    session.onPointerCancel = { [weak input] in input?.cancelPointerInput() }
    session.motionSink = self
  }

  /// Whether the Game menu's Shake can play.
  var canShake: Bool { mode == .play && engineHasMotion && session?.isEnabled == true }

  /// One default shake, whether or not the profile has a shake control.
  func shake() {
    guard canShake, let session else { return }
    // Motion moves on the monitor's ticks, so an empty profile needs it from here on.
    hasShaken = true
    watchEvents()
    session.shakeAfterMenuTracking { [weak self] in
      self?.canShake == true && self?.events?.isListening == true
    }
  }

  private func remember() {
    guard let session, hasControls,
      (defaults.object(forKey: WindowStateKeys.usesGameControls) as? Bool) != session.isEnabled
    else { return }
    defaults.set(session.isEnabled, forKey: WindowStateKeys.usesGameControls)
  }

  func toggle() {
    guard hasControls else { return }
    session?.toggleEnabled()
    remember()
  }

  /// Call after every change of the input view's source size, zero included.
  func displaySizeChanged() {
    editor?.recording?.displaySizeChanged()
    session?.setDisplaySize(width: input.sourceSize.width, height: input.sourceSize.height)
  }

  /// Lifts every finger and frees the pointer. The backtick key may have
  /// switched the mapping since the last call, so this also saves that.
  func focusLost() {
    placement?.endDrag()
    session?.focusLost()
    remember()
  }

  /// The editor needs the size of the display, never its pixels.
  func edit(overGame: Bool = false) {
    session?.focusLost()
    if let editor {
      if overGame { editor.place() } else { editor.show() }
      return
    }
    guard let files, opening == nil else { return }
    let size = input.sourceSize
    opening = Task { [weak self, loading] in
      defer { self?.opening = nil }
      await loading?.value
      guard !Task.isCancelled else { return }
      let contents = await files.openEditor()
      guard let self, !Task.isCancelled, self.session != nil else { return }
      let document = ProfileDocument(files: files, contents: contents)
      if self.importFailed, contents.saved?.origin != .user {
        let reason = "Emulatte couldn’t import your previous game controls. You can set up new controls in the editor."
        document.message = [document.message, reason].compactMap { $0 }.joined(separator: " ")
        self.importFailed = false
      }
      let editor = ControlsEditorWindow(
        document: document, input: self.input,
        displaySize: self.input.sourceSize == .zero ? size : self.input.sourceSize,
        availability: self.availability
      ) { [weak self] profile, placing in self?.saved(profile, placing: placing) }
      editor.setMotionSupport(self.engineHasMotion)
      editor.placementChanged = { [weak self] in self?.placementChanged?() }
      editor.onClose = { [weak self] in self?.editor = nil }
      self.editor = editor
      if overGame && editor.canPlace { editor.place() } else { editor.show() }
    }
  }

  private func saved(_ profile: ControlProfile, placing: Bool) {
    guard let session else { return }
    // The editor validated it before saving.
    try? session.load(profile)
    // The standalone editor enables the saved profile. Placement keeps
    // the choice the player made before entering it.
    if hasControls && !placing { session.setEnabled(true) }
    watchEvents()
    remember()
  }

  func confirmClose(retry: @escaping @MainActor @Sendable () -> Void) -> Bool {
    editor?.confirmClose(retry: retry) ?? true
  }

  /// The window is closing. Releases everything and closes the editor unasked.
  /// A forced close must keep unsaved changes before the launcher exits.
  func close() -> Task<Void, Never>? {
    loading?.cancel()
    opening?.cancel()
    remember()
    events?.stop()
    events = nil
    session = nil
    input.onGamepadReport = nil
    guard let editor else { return nil }
    let document = editor.document
    editor.close()
    return Task { [draftRecovery] in
      do { try await document.keepUnsavedChanges() }
      catch { draftRecovery.failed(error, for: document.files.package) }
    }
  }

  private func controller(_ report: GamepadReport) -> Bool {
    guard let session, let events, session.usesController else { return false }
    // A press while a menu or the editor has input must not play on return.
    if !events.controller(ControllerState(report)) { session.resetController() }
    return true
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
