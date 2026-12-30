# Game controls

This library turns keyboard, mouse, trackpad and controller input into touch contacts and motion readings. Each app window uses it through `WindowControls` in `macOS/Player`.

## What is here

| Piece | File | Job |
| --- | --- | --- |
| `ControlEngine` | `ControlEngine.swift`, `ControlMotion.swift` | Inputs to contacts |
| `ControlProfile` | `ControlProfile.swift`, `ProfileFile.swift` | The controls of one app and their file format |
| `ProfileStore` | `ProfileStore.swift` | One profile per Android package, in a folder you pass |
| `ControlPresets` | `ControlPresets.swift` | Five starting layouts plus Tilt Steering on engines with motion support |
| `ControlsSession` | `ControlsSession.swift` | What one display window owns |
| `ProfileHistory` and editing helpers | `ProfileEditing.swift` | Undo, dragging and warnings for the editor |
| `ControlPlacement` and `ControlFit` | `ControlPlacement.swift`, `ControlFit.swift`, `ControlAlignment.swift` | Visible positions, dragging and center alignment in the editor and live game |
| `ControlsEvents` | `macOS/Player/ControlsEvents.swift` | `NSEvent` in, cursor capture, ticks |
| `ControlsEditorWindow` | `macOS/Player/ControlsEditor*.swift` | The editor |
| `WindowControls` | `macOS/Player/WindowControls.swift` | Joins the pieces above to one window |

`ProfileStore.profile(for:)` returns the user's profile, then a bundled profile for that package, then nil. No profile is bundled for any package. The editor offers the same starting layouts for all apps.

Package names are case sensitive. The store uses `<package>.json` and adds
leading tildes when another package already uses that spelling with different
capitalization. A folder lock lets readers run together and gives one writer
at a time access to the folder while it chooses and updates the file.

## Keys

| Key | Effect |
| --- | --- |
| Backtick (key code 50) | Switches the controls off and on. Off, every other input behaves as without controls. ISO keyboards use the key above Tab (key code 10). |
| Esc | Frees a captured pointer. Otherwise it is an ordinary key. |
| Tab | Captures the pointer in Movement and Mouse Look and in a new mouse-look control. This is a binding, so the user can change it. |

The backtick key does nothing special while the profile has no controls, so it can still be typed. Command shortcuts always go to the Mac.

Mouse look releases the pointer when the window loses focus or becomes covered, when the app hides or deactivates, and when macOS changes Spaces, switches users or sleeps. A hidden view may stop getting display ticks, so the window listens for these changes directly. Opening Mission Control without changing Spaces may leave the window active. AppKit has no documented notification for that gesture alone.

## Key order

A key press is offered in this order.

1. The game controls, when the mapping is on and the profile binds the key.
2. Typing, when an Android text editor has input on the window.
3. The engine's keyboard, as a raw key.

If the game takes a Shift, Control or Option press, that key stays with the game until release. Holding a bound Control to crouch and pressing an unbound C sends C. A click or a switch to typing also leaves that Control out. The other Control key still works independently.

While `InputView.isTypingText` is true, the keyboard belongs to typing and step 1 is skipped. A person can write in a game's chat box without switching the mapping off. Bound keys and modifier keys type then. Space still picks a Pinyin candidate when the profile binds Space. The key above Tab types unless it stops a macro. A password field counts like any other field. It has no input context and the keyboard layout types into it, but the rule reads only `isTypingText`.

Getting back to playing needs no switch. Keys play again as soon as the editor loses input, for example when the message is sent, when Back closes the field or after a click elsewhere in the game.

A few events still reach the controls while the window types.

| Event | Why |
| --- | --- |
| A fresh press of the key above Tab without Command during a macro | It stops the macro even during composition. The press, repeats and release stay out of the text field |
| Any key release | A finger that a key put down must lift |
| A repeat of a key the controls used before the editor took input | The held key must not be typed. A new press of it is typed, even if its release was missed |
| A press with Command | The controls never use it, and it lifts what they hold |
| Esc while mouse-look holds the pointer and `InputView.isComposingText` is false | It frees the pointer. The next Esc goes to the editor |

The mouse, the trackpad and a controller are not part of this rule. They keep driving the controls while the person types.

The guest names an editor only when it takes text. An editor of input type `TYPE_NULL`, which games and terminals use for raw keys, does not count, and neither do the lock screen and Settings password fields, which get raw keys. A game that keeps a text field focused all the time therefore gets no mapped keys until the field loses input.

`KeyOrder` in this library holds the rule, and `ControlsEvents` asks it for every key. It only decides whether the controls see a key. A key they do not use goes on to `InputView.keyDown`, and from there through `KeyGate` in `Runtime/Input`, which is the one place that puts keys and text in order. The controls send touches and never a key or a text operation, so nothing of theirs goes around the gate. Typing still needs a click in the window first, or a finger that the controls put down. Both move Android's keyboard to that display. Without the second a game that has the mouse could never be typed into, because it uses every click itself.

## How a window uses it

`DisplayWindow` owns one `WindowControls`. It calls `start(package:title:)` when it opens an app, `displaySizeChanged()` after each change of `InputView.sourceSize`, `focusLost()` when the view releases its input and `close()` when the window closes. The Android System window never calls `start`, so it has no controls.

`start` reads `Controls/<package>.json` in the app's Application Support folder and makes a `ControlsSession`. Instances with the same package share its profile and draft. Each launcher remembers whether the controls are on. A package without a file gets an empty profile. A file that cannot be read shows an alert and also leaves the profile empty. Saving in the editor replaces such a file.

`ControlsEvents` reads the window's events through a local monitor, ahead of `InputView`. The monitor runs only while the profile has controls. With an empty profile every event reaches `InputView` as it would without this library.

`WindowControls` gives each session a `GameTouches` sink. It passes the contacts to `InputView.setGameContacts`, and the view sends them together with its own pointer finger. The engine tracks ten contacts per display. Before the pointer's finger goes down, `InputView` asks `reservePointerContact`, so the pointer never displaces a finger of the controls. The controls use contact IDs 2 to 11 and the pointer uses 1.

A controller reaches the session through `InputView.onGamepadReport`. While the profile binds the controller and the mapping is on, Android sees a controller at rest. Otherwise the controller reaches Android as it does without controls.

## Motion and the Shake menu item

Android has one set of sensors across all windows. The window that has the keyboard drives them.

A Mac has no motion sensor that Android could read, so motion comes from the controls a profile holds.

| What moves the phone | How |
| --- | --- |
| Keys, mouse buttons and controller buttons | A tilt control binds them to lean left, lean right, push the top away and pull it closer. Tilt Steering uses A, D and the arrow keys |
| The pointer | A tilt control's mouse binding, held, steers with the pointer. 200 points are full tilt |
| A shake | A shake control's binding, or Game > Shake, which needs no control |

A controller's own motion sensor is not read. The library has no input for it.

`WindowControls` is the session's `MotionSink`. It posts each reading as the engine's `motion` command and a nil reading as `motion off`. It sends nothing unless the engine lists `motion` among its features. Disabling the controls, losing focus, loading a profile and closing the window all cancel active motion and send `motion off`.

Motion moves on the event monitor's ticks. The monitor stops when a profile becomes empty, which closes the session and lets go of the sink, so `WindowControls` sets the sink again each time the monitor starts. Game > Shake starts the monitor for an empty profile, and it then stays on for that window.

Game > Shake is enabled while the app shows a frame, the mapping is on and the engine takes motion. The shake starts after the menu closes if the window still has the keyboard. Tilt keys type while a text field has input.

### Steering and shake

Choose **Tilt Steering** in **Starting Layout…** to steer. A and left lean left.
D and right lean right. Up pushes the top away. Down pulls it closer.
In the editor, select Tilt or Shake in the Control picker. Neither has a touch
point. Version 2 adds both kinds. Version 1 files keep their bindings and
settings. Saving writes version 2 unless a macro needs version 3.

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

Each app's Game menu has these items.

| Item | Action | State |
| --- | --- | --- |
| Edit Game Controls… | Opens the editor, or brings it forward | Enabled while the app shows a frame and Android runs |
| Place Game Controls… | Puts the handles over the live game | Needs a running game with a picture and at least one position to edit. Unavailable during a file operation, macro recording or sheet. |
| Enable Game Controls | Switches the mapping off and on | Check mark while the mapping is on. Disabled while placing controls or when the profile is empty |
| Shake | Plays one default shake | Requires a frame, active mapping and engine motion support. Disabled while placing controls. |

Enable Game Controls has a tooltip that names the key above Tab. It has no key equivalent, because the session takes that key before the menu sees it.

The mapping's on or off state is saved under `usesGameControls` in the launcher's own defaults, as before. Saving in the separate editor switches the mapping on. Saving over the game keeps the current setting.

## The editor

The editor opens in its own window with a blank canvas the same shape as the display. The panel can include protected content, so the editor receives only its dimensions. Quitting the app or pressing the window's close button asks about unsaved changes.

Use Edit > Undo (Cmd-Z) and Edit > Redo (Shift-Cmd-Z) to step through changes. Edit > Delete (Cmd-Delete) removes the selected control. In a text field, these shortcuts edit the text. With no text selected, Cmd-Delete deletes back to the start of the line. File > Save (Cmd-S) writes the profile.

If another window saves different controls or removes the profile while you edit, Save leaves your changes open. Export them to a backup folder before closing the editor. Reopen it to see the latest controls. If the file became unreadable while you were editing, reopen it to see the repair warning before saving.

When Android stops, the window keeps unsaved changes in `Controls/Drafts/<package>.json` without asking. Reopening the editor restores the changes and leaves the draft on disk. Save removes it after writing the profile. Revert and Discard remove it without changing the saved profile.

Activities of one package share one draft. The editor checks the open file and its contents under the folder lock before removing or replacing it. If another launcher has written a newer draft, that file stays. An unreadable draft stays too, and the editor reports the problem. File operations run off the main thread. A close or quit during a save waits for the result.

### Starting layouts

[Starting Layout…](../../Docs/Guide/Controls.md#choose-a-starting-layout) shows the controls and keys for each layout. Applying one replaces the draft in one undo step. The editor asks before replacing any controls. Only Save writes the new profile.

[ControlPresets](ControlPresets.swift) builds a profile from the current picture's width divided by its height. It ignores the bars around the picture. Offsets from the bottom corners use the shorter side, so the four directions stay equally spaced. Joystick radii use 12% of that side and swipes travel 20%. The existing profile minimum for either distance is 1% of picture height.

Afterward, positions scale with the picture like any other controls. Rotating or resizing never reapplies a layout. To add another choice, define its controls and key summary in `ControlPresets.swift` and add it to `all`. Saved profiles contain the actual controls and have no dependency on the catalog.

### Place controls over a game

Choose **Game > Place Game Controls…** or click **Place in Game…** in the editor. The editor steps aside. The game keeps drawing under the controls. [ControlsPlacementView](../../macOS/Player/ControlsPlacementView.swift) uses only the picture rectangle. It never asks for a frame. [ControlPlacement](ControlPlacement.swift) maps the handles to the picture, leaving out any bars around it. A resize or a turn changes the display proportions without changing the profile.

[ControlFit](ControlFit.swift) moves a joystick just far enough inside the picture to keep its full travel. Only a joystick too large to fit anywhere gets a smaller radius. Swipes keep their start and each touch stops at the edge on each axis. Pinches and rotations keep their center and use the space around it. The engine, both canvases and VoiceOver use this placement. The editor marks a joystick when its center moves or its radius shrinks by at least one Mac point in the game picture. The inspector keeps the original values. Dragging or nudging starts at the visible handle. Moving a control preserves its stored size.

If the editing bar covers a control, click the arrow beside **Done** to move the bar to the other edge. Drag a control or its resize handle. A swipe has a handle at each end. Each tap and swipe in a macro has its own step number. Tilt, shake and waits have no position. Tab and Shift-Tab move between handles, including ones that overlap. The arrow keys move the selected handle one point at a time. Hold Shift to move ten points. VoiceOver announces the handle name and its position as percentages across and down when you select it with Tab. For a joystick, it also explains any visible adjustment. Arrow keys then announce just the joystick position.

The game releases its keys, controller, pointer and touches on entry. The two clipboard commands in **Edit** are unavailable. If you turned on **Sync plain text**, automatic clipboard sharing continues. While placing controls, the usual Save, Delete, Undo and Redo commands work on the same draft as the separate editor. **Done** and Escape end placement. They keep changes in the draft and bring the editor back if it was open or changes still need saving. Click in the game again before typing or using the controls.

### Recording a macro

Select a macro or choose Add > Macro, then click Record. The editor warns, "Recordings store where you tap. Do not record passwords or PINs." [MacroRecording](../../macOS/Player/MacroRecording.swift) brings the Android window forward. A red dot and the word Recording appear above the game once the display is ready. Mapped keys and mouse controls are off during recording. Click Stop in the Android window or press Escape in the editor.

[MacroRecorder](MacroRecorder.swift) gets the press and release positions and times from `InputView` as you play. If the two points are less than 4 Android display pixels apart, it records a tap at the press position. Otherwise the recorder draws a straight swipe between the two points. It drops unfinished gestures.

The recorder rounds times to hundredths of a second. It keeps each hold between 0.01 and 60 seconds. It splits longer pauses into waits of at most 60 seconds. If the waits and the next gesture together would exceed 1,000 steps, it drops both and stops. It also stops when the macro fills up.

A nonempty recording replaces the macro's steps in one edit. Undo restores the previous steps. An empty recording leaves the macro alone.

### Playing a macro

**Repeat count** sets the total runs per press, from 1 to 999. Three digits keep a mistyped count from starting thousands of runs. The player reuses the same steps. With a count of 1, another press during playback queues one replay. With a higher count, extra presses do nothing until the last run ends. The window shows how many runs follow the current one.

**Speed** divides each duration by 0.5, 1, 2 or 4. At half speed a 60 second hold or wait lasts 120 seconds. Waits can reach zero. Taps and swipes keep the recorder's 10 ms minimum. The player finishes at most one step per tick and sends the last swipe position before lifting. A slow display can stretch short steps.

Android sets no single minimum that works for every game. Its [input tool](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/services/core/java/com/android/server/input/InputShellCommand.java) sends a tap with the same timestamp for down and up. For a swipe it sends moves during the requested time. Check fast gestures in the target game.

Versions 1 and 2 play once at recorded speed. Saving a different count or speed writes version 3 so older players refuse the file instead of losing the settings. Restoring all macros to one run at 1× lets you export version 2 again.

## Layouts from the earlier editor

The earlier editor saved a JSON array under `touchBindings` in each launcher's defaults. On the first launch for a package without a profile file, `ProfileFiles` converts each entry into a tap button on the same key and spot. If another launcher saves first, both load that profile. The defaults entry stays in place. `LegacyLayoutTests` checks the old format against `TouchBinding.swift`.

The editor has no Clear All button.

## Limits

For touches the engine allows ten contacts per display, and the wiring adds no limit of its own. The editor's ranges are the ones `ControlProfile.validate()` enforces. A profile file holds at most 1 MiB, 256 controls, 256 bindings in one control, 1000 steps in one macro and 1000 characters in an id or a label. `ControlLimits` has the numbers. They keep a damaged or hostile file from stalling the window. A pipe or a device in place of a file is refused. The editor window opens at 1040 by 700 points and its content cannot go below 760 by 480.
