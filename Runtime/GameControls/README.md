# Game controls

This library turns keyboard, mouse, trackpad and controller input into touch contacts and motion readings. Each app window uses the touch part through `WindowControls` in `macOS/Player`. Motion is not wired yet. Its section below lists the lines it needs.

## What is here

| Piece | File | Job |
| --- | --- | --- |
| `ControlEngine` | `ControlEngine.swift`, `ControlMotion.swift` | Inputs to contacts |
| `ControlProfile` | `ControlProfile.swift`, `ProfileFile.swift` | The controls of one app and their file format |
| `ProfileStore` | `ProfileStore.swift` | One profile per Android package, in a folder you pass |
| `ControlPresets` | `ControlPresets.swift` | Four generic starting layouts |
| `ControlsSession` | `ControlsSession.swift` | What one display window owns |
| `ProfileHistory` and editing helpers | `ProfileEditing.swift` | Undo, dragging and warnings for the editor |
| `ControlsEvents` | `macOS/Player/ControlsEvents.swift` | `NSEvent` in, cursor capture, ticks |
| `ControlsEditorWindow` | `macOS/Player/ControlsEditor*.swift` | The editor |
| `WindowControls` | `macOS/Player/WindowControls.swift` | Joins the pieces above to one window |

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

## How a window uses it

`DisplayWindow` owns one `WindowControls`. It calls `start(package:title:)` when it opens an app, `displaySizeChanged()` after each change of `InputView.sourceSize`, `focusLost()` when the view releases its input and `close()` when the window closes. The Android System window never calls `start`, so it has no controls.

`start` reads `Controls/<package>.json` in the app's Application Support folder and makes a `ControlsSession`. A package without a file gets an empty profile. A file that cannot be read shows an alert and also leaves the profile empty. Saving in the editor replaces such a file.

`ControlsEvents` reads the window's events through a local monitor, ahead of `InputView`. The monitor runs only while the profile has controls. With an empty profile every event reaches `InputView` as it would without this library.

`WindowControls` is the session's `ControlsSink`. It passes the contacts to `InputView.setGameContacts`, and the view sends them together with its own pointer finger. The engine tracks ten contacts per display. Before the pointer's finger goes down, `InputView` asks `reservePointerContact`, so the pointer never displaces a finger of the controls. The controls use contact IDs 2 to 11 and the pointer uses 1.

A controller reaches the session through `InputView.onGamepadReport`. While the profile binds the controller and the mapping is on, Android sees a controller at rest. Otherwise the controller reaches Android as it does without controls.

## Motion and the Shake menu item

This part is not wired yet. The lines below were written before `WindowControls`
existed. The session and its events now live there, so that is where
`session.motionSink` gets set and where `controls?` below points.

Android has one set of sensors across all windows. The focused window drives them.
After `session.motionSink = self`, the sink uses this extension in `DisplayWindow.swift`.

```swift
extension DisplayWindow: MotionSink {
  func setMotion(_ reading: MotionReading?) {
    guard let reading else { return control.post(.motionOff) }
    control.post(.motion(
      acceleration: reading.acceleration, gyroscope: reading.gyroscope, magnetic: reading.magnetic))
  }

  var canShake: Bool { canEditGameControls && controls?.isEnabled == true }
  func shake() {
    if canShake { controls?.shake(at: ProcessInfo.processInfo.systemUptime) }
  }
}
```

Add this item in `installMenus` beside Enable Game Controls.

```swift
game.addItem(
  withTitle: "Shake", action: #selector(LauncherDelegate.shake(_:)), keyEquivalent: ""
).target = NSApp.delegate
```

Add the action to `LauncherDelegate` and the case to its menu validation switch.

```swift
@objc func shake(_ sender: Any?) { controller?.shake() }

// In validateMenuItem(_:)
case #selector(shake(_:)): return controller?.canShake == true
```

The menu plays one default shake even with an empty profile. Keep the existing
`focusLost()` and `controlEvents?.stop()` calls. Stop before closing the control
socket. Stop calls `session.close()`. Disabling controls, losing focus, loading a
profile and closing the window all cancel active motion and send `motion off`.

### Steering and shake

Choose **Tilt with A, D and the arrow keys** to steer. A and left lean left.
D and right lean right. Up pushes the top away. Down pulls it closer.
In the editor, select Tilt or Shake in the Control picker. Neither has a touch
point. Version 2 adds both kinds. Version 1 files keep their bindings and
settings. The next save writes version 2.

| Setting | Default | Range and effect |
| --- | --- | --- |
| Maximum tilt | 30° | 1° to 90° from upright. Diagonal input shares the angle. |
| Response | 0.18 s | 0.1 to 2 s. Large angles can take longer so a reversal fits the gyro range. |
| Return to rest | On | Off keeps the last target after release. Opposite directions together center that axis. |
| Mouse steering | Unbound | Hold the binding to steer. Move 200 points for full tilt. Release it to resume the keys. |
| Shake strength | 18 m/s² | 0.1 to 29 m/s² sideways. This leaves room for gravity at a steady tilt. |
| Shake duration | 0.5 s | 0.1 to 5 s. Each press starts a fresh burst of whole cycles near 6 Hz. |

One tilt control sets the phone's orientation. Shake adds to it. The sensor
sits 2 cm above the pivot so turns also accelerate it. The axes follow
[Android's sensor coordinates](https://developer.android.com/develop/sensors-and-location/sensors/sensors_overview#sensors-coords).
X points right, Y up and Z out of the screen. Upright gravity reads +9.80665
on Y. The magnetic field reads (0, 5.9, -48.4) µT. The controls keep the
heading fixed.

Samples use the window's event and refresh clock. They are at least 10 ms
apart. A reset goes out immediately, even between ticks. The engine clamps
each axis to ±39.3 m/s², ±16.46 rad/s and ±2000 µT respectively.

## Menu items

Each app's Game menu has both items.

| Item | Action | State |
| --- | --- | --- |
| Edit Game Controls… | Opens the editor, or brings it forward | Enabled while the app shows a frame and Android runs |
| Enable Game Controls | Switches the mapping off and on | Check mark while the mapping is on. Disabled while the profile is empty |

The second item has a tooltip that names the key above Tab. It has no key equivalent, because the session takes that key before the menu sees it.

The mapping's on or off state is saved under `usesGameControls` in the launcher's own defaults, as before. Saving controls in the editor switches the mapping on.

## The editor

The editor opens in its own window over a still picture of the app, taken with `FrameDisplayView.snapshot()`. Without a frame it draws a plain rectangle of the display's shape. Quitting the app or pressing the window's close button asks about unsaved changes. A window that closes because Android stopped does not ask.

## Layouts from the earlier editor

The earlier editor saved a JSON array under `touchBindings` in each launcher's defaults. On the first `start` for a package without a profile file, `WindowControls` converts that array with `ControlProfile(name:legacyData:)` and saves it as the package's profile. Each entry becomes a tap button on the same key and spot. The defaults entry is left in place and is not read again once the file exists. `TouchBinding.swift` stays because `LegacyLayoutTests` checks the old format with it.

Two things differ from the earlier editor. The new one works over a still picture in its own window, and it has no Clear All button.

## Limits

For touches the engine allows ten contacts per display, and the wiring adds no limit of its own. The editor's ranges are the ones `ControlProfile.validate()` enforces. The editor window opens at 1040 by 700 points and its content cannot go below 760 by 480.
