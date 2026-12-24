# Game controls

This library turns keyboard, mouse, trackpad and controller input into touch contacts. The app does not use it yet. This page lists the lines that connect it.

## What is here

| Piece | File | Job |
| --- | --- | --- |
| `ControlEngine` | `ControlEngine.swift`, `ControlMotion.swift` | Inputs to contacts |
| `ControlProfile` | `ControlProfile.swift`, `ProfileFile.swift` | The controls of one app and their file format |
| `ProfileStore` | `ProfileStore.swift` | One profile per Android package, in a folder you pass |
| `ControlPresets` | `ControlPresets.swift` | Three generic starting layouts |
| `ControlsSession` | `ControlsSession.swift` | What one display window owns |
| `ProfileHistory` and editing helpers | `ProfileEditing.swift` | Undo, dragging and warnings for the editor |
| `ControlsEvents` | `macOS/Player/ControlsEvents.swift` | `NSEvent` in, cursor capture, ticks |
| `ControlsEditorWindow` | `macOS/Player/ControlsEditor*.swift` | The editor |

`ProfileStore.profile(for:)` returns the user's profile, then a bundled profile for that package, then nil. No profile is bundled for any package. The presets are only offered in the editor.

Package names are case sensitive. The store uses `<package>.json` and adds
leading tildes when another package already uses that spelling with different
capitalization. A folder lock lets readers run together and gives one writer
at a time access to the folder while it chooses and updates the file.

## Keys

| Key | Effect |
| --- | --- |
| Backtick (key code 50) | Switches the controls off and on. Off, every other input behaves as without controls. ISO keyboards use the key above Tab (key code 10). |
| Esc | Frees a captured pointer. Otherwise it is an ordinary key. |
| Tab | Captures the pointer in the mouse-look preset and in a new mouse-look control. This is a binding, so the user can change it. |

The backtick key does nothing special while the profile has no controls, so it can still be typed. Command shortcuts always go to the Mac.

## `InputView`

The session reads events before `InputView` does, so the key and mouse handlers stay as they are. `InputView` only has to send the game contacts with its own, and share the ten contacts.

Add these members.

```swift
private var gameContacts: [TouchContact] = []
public var reservePointerContact: () -> Bool = { true }
public var releasePointerContact: () -> Void = {}
/// Returns true when the game controls take the controller.
public var onGamepadReport: ((GamepadReport) -> Bool)? {
  didSet { gamepad.redirect = onGamepadReport }
}

public func setGameContacts(_ contacts: [TouchContact]) {
  gameContacts = contacts
  postTouches()
}
```

Change these lines.

```swift
// canStartTouch
keyTouches.count + gameContacts.count + (pointerTouch == nil ? 0 : 1) < 10

// postTouches, first line
var contacts = gameContacts + keyTouches.map(\.contact)

// touch(_:), after `guard !video.isEmpty`
guard pointerTouch != nil || reservePointerContact() else { return }

// liftPointer, after `pointerTouch = nil`
releasePointerContact()

// liftAllTouches, after `pointerTouch = nil`
if hadPointer { releasePointerContact() }
```

A controller needs two changes in `GamepadInput.swift`. Skip them and controller bindings in a profile do nothing, while the controller still reaches Android as it does now.

```swift
// GamepadInput
public var redirect: ((GamepadReport) -> Bool)?
// Where it makes the session:
let session = GamepadSession(control: control) { [weak self] in self?.redirect?($0) ?? false }

// GamepadSession takes and keeps `redirect: @escaping (GamepadReport) -> Bool`.
// First line of its send(_:):
let report = redirect(report) ? GamepadReport() : report
```

## `DisplayWindow`

Add `import GameControls` and these members.

```swift
private var controls: ControlsSession?
private var controlEvents: ControlsEvents?
private var gameContacts: [Int: TouchContact] = [:]
private var editor: ControlsEditorWindow?  // replaces TouchEditor
private var package: String?
private let profiles = ProfileStore(
  folder: PlayerPaths.support.appending(path: "Controls", directoryHint: .isDirectory))
```

The window is the sink.

```swift
extension DisplayWindow: ControlsSink {
  func touchDown(contact id: Int, x: Double, y: Double) {
    gameContacts[id] = TouchContact(id: UInt32(id), x: x, y: y)
  }
  func touchMove(contact id: Int, x: Double, y: Double) { touchDown(contact: id, x: x, y: y) }
  func touchUp(contact id: Int, x: Double, y: Double) { gameContacts[id] = nil }
  func touchesDidChange() {
    input.setGameContacts(gameContacts.keys.sorted().compactMap { gameContacts[$0] })
  }
}
```

Call `startControls()` from `open(_:guest:)` after setting `package = app.package`. It also carries over a layout saved by the old editor. It replaces the `touchBindings` block in `init`.

```swift
private func startControls() {
  guard lease != nil, controls == nil, let package else { return }
  do {
    if try profiles.userProfile(for: package) == nil,
      let data = UserDefaults.standard.data(forKey: "touchBindings")
    {
      let old = try ControlProfile(name: window.title, legacyData: data)
      if !old.controls.isEmpty { try profiles.save(old, for: package) }
    }
    let profile =
      try profiles.profile(for: package)?.profile ?? ControlProfile(name: window.title)
    let session = try ControlsSession(
      profile: profile, width: input.sourceSize.width, height: input.sourceSize.height,
      sink: self, toggleKey: ControlsEvents.toggleKey)
    session.setEnabled(UserDefaults.standard.object(forKey: "usesGameControls") as? Bool ?? true)
    let events = ControlsEvents(session: session, view: input)
    events.isAllowed = { [weak self] in self?.input.isInputEnabled == true }
    input.reservePointerContact = { [weak session] in session?.reservePointerContact() ?? true }
    input.releasePointerContact = { [weak session] in session?.releasePointerContact() }
    input.onGamepadReport = { [weak self] in self?.controller($0) ?? false }
    events.start()
    controls = session
    controlEvents = events
  } catch {
    // A damaged file must not stop the app from opening.
    showError(error, title: "Cannot load game controls")
  }
}
```

`ControlsEvents` sets `session.onChange`. Do not replace it.

For the controller:

```swift
private func controller(_ report: GamepadReport) -> Bool {
  guard controls?.usesController == true else { return false }
  let names: [(GamepadReport.Buttons, ControllerButton)] = [
    (.a, .a), (.b, .b), (.x, .x), (.y, .y), (.leftShoulder, .leftShoulder),
    (.rightShoulder, .rightShoulder), (.leftStick, .leftStick), (.rightStick, .rightStick),
    (.start, .start), (.select, .select), (.mode, .mode),
  ]
  var state = ControllerState(
    buttons: Set(names.filter { report.buttons.contains($0.0) }.map(\.1)),
    leftX: Double(report.leftX), leftY: Double(report.leftY),
    rightX: Double(report.rightX), rightY: Double(report.rightY),
    leftTrigger: Double(report.leftTrigger), rightTrigger: Double(report.rightTrigger))
  if report.hatX < 0 { state.buttons.insert(.dpadLeft) }
  if report.hatX > 0 { state.buttons.insert(.dpadRight) }
  if report.hatY < 0 { state.buttons.insert(.dpadUp) }
  if report.hatY > 0 { state.buttons.insert(.dpadDown) }
  _ = controlEvents?.controller(state)
  return true
}
```

Add one line at each of these places.

```swift
// input.onFocusLost closure
self?.controls?.focusLost()

// after each `input.sourceSize = ...` in handle(_:), in place of `editor?.sourceSize = ...`
controls?.setDisplaySize(width: input.sourceSize.width, height: input.sourceSize.height)

// windowWillClose
if let controls { UserDefaults.standard.set(controls.isEnabled, forKey: "usesGameControls") }
controlEvents?.stop()
editor?.close()
```

Replace the old editor and toggle code.

```swift
var usesGameControls: Bool {
  controls?.isEnabled == true && controls?.profile.controls.isEmpty == false
}
var canToggleGameControls: Bool {
  canEditGameControls && controls?.profile.controls.isEmpty == false
}
func toggleGameControls() { if canToggleGameControls { controls?.toggleEnabled() } }

func editGameControls() {
  guard canEditGameControls, let package else { return }
  controls?.focusLost()
  let editor = ControlsEditorWindow(
    package: package, title: window.title, store: profiles, preview: nil,
    displaySize: input.sourceSize
  ) { [weak self] profile in
    // Saving has already validated it.
    try? self?.controls?.load(profile)
  }
  editor.onClose = { [weak self] in self?.editor = nil }
  self.editor = editor
  editor.show()
}

/// False when the user cancels, to keep unsaved controls.
func confirmQuit() -> Bool { editor?.confirmClose() ?? true }
```

Also delete the `bindings` property, `setGameControls`, the `editor` branch in `focusContent` and `editor?.frame` in `resize`.

In `LauncherDelegate.applicationShouldTerminate`, before `controller.close()`:

```swift
if !controller.confirmQuit() { return .terminateCancel }
```

`preview` is nil because `FrameDisplayView` cannot return its last frame yet. The editor then draws a plain rectangle of the display's shape. A `snapshot() -> NSImage?` on `FrameDisplayView` is all it needs.

## Menu items

The Game menu in `installMenus` already has both items. They need no new selectors.

| Item | Action | State |
| --- | --- | --- |
| Edit Game Controls… | `editGameControls(_:)` | Enabled with `canEditGameControls` |
| Enable Game Controls | `toggleGameControls(_:)` | Check mark from `usesGameControls`, enabled with `canToggleGameControls` |

Consider adding the backtick key to the second item's tooltip. Do not give it a key equivalent, because the session takes the key before the menu sees it.

## `TouchEditor.swift`

Remove it once the lines above are in. The new editor replaces it, and `startControls()` converts old layouts. Two differences: the new editor works over a still picture in its own window, and it has no Clear All button. `InputView.touchBindings` and its key touch code can go at the same time. Keep `TouchBinding.swift` while `LegacyLayoutTests` uses it to check the old format.

## Limits

The engine allows ten contacts per display. The editor's ranges are the ones `ControlProfile.validate()` enforces. The editor window opens at 1040 by 700 points and its content cannot go below 760 by 480.
