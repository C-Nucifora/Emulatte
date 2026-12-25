# Android accessibility on Mac

## Ownership

The manager publishes a `SessionRecord` before it wakes launchers. It stays
alive when the last app window closes. Keep a single `AccessibilitySession`
there. A launcher can exit at any time, so it must never own the service.

Each window already has a direct route to the guest socket. Its process owns
the AppKit objects, opens one `AccessibilityWatch` and sends actions on that
display. Android System uses display 0 in the manager. App windows use the
logical Android id from `guest.displays()`. A port or lease index can point
to a different display after a relaunch.

## Permission and privacy

With Android running, open **Emulatte > Settings > Android accessibility**.
Turn on VoiceOver or Switch Control. The manager asks once for each Android
instance. Choose **Don’t Allow** to keep sharing off. To change your mind,
use **Share Android Text and Controls…** or **Stop Sharing Android Text and
Controls** in Settings.

You can withdraw a saved permission after restarting the manager with both
Mac features off. For a managed instance, Settings checks the local preference
keys for that instance. For an attached guest, Settings reads `a11y.status`
only if it needs the identity to check a saved allowance. Neither path opens
the service or shows a permission sheet.

While Android is unlocked, macOS can read text and use controls, including
in windows that block screenshots. Opening the notification shade on Android
System can expose private notifications, even when notification mirroring
is off. Screenshots and recording stay disabled. The prompt, Settings and
logs contain no window text.

The manager first asks for `a11y.status`. This returns only a guest instance
UUID, a permission revision and a revocation flag. The Mac stores the
decision in its preferences under the guest UUID and the managed instance
UUID. Attached guests use their own guest UUID in a separate namespace.
A fresh Android data disk gets a new identity. A prompt interrupted by pause,
quit or turning both features off counts as a refusal.

An explicit request survives a temporary status failure. After you choose
**Allow**, the manager remembers your answer in memory while it retries the
same guest and revision. It saves the allowance only after `ready`. A pause,
cancellation, rejection or change of guest or revision ends that attempt.
A saved allowance alone cannot override Android’s revocation flag.

Only an allowed revision permits `a11y.connect`. After `ready`, the manager
publishes that connection’s grant in the private session record. Each window
watches the record’s directory for atomic replacements. It checks the manager,
session, socket path and current grant before opening a watch, accepting
events or sending actions. Getters only use the cached tree. Losing the
grant detaches the tree and cancels queued work.

Both processes observe the VoiceOver and Switch Control properties of
`NSWorkspace` with KVO. Turning both off, pausing or stopping Android closes
the sockets. The Mac retries a lost connection, transient unbind, disabled
watch or busy or unavailable service after one second. Removing the service in
Android Settings changes the guest’s saved revision, even if the socket
breaks before the Mac receives `revoked`. That stops automatic reconnection.
Use Emulatte Settings to allow sharing again. An older guest, an unrecognized
rejection or a malformed reply leaves sharing off. Only a confirmed unsupported
operation prompts advice to update the guest. There is no legacy fallback.

## Wiring

`LibraryModel.swift` creates the manager’s session in `session.onReady`
before the `ownsEngine` guard. The session uses the library window for its
permission sheet. `RuntimeView.swift` shows the decision and Settings buttons.
`session.onPause` calls `setPaused`. `session.onStop` stops and releases the
session. The window’s watch cannot grant permission.

`DisplayWindow.swift` has the property and method below. It keeps the watch
when a reopen resolves to the same id. If launch fails, the old display is
still usable.

```swift
private var accessibilityWatch: AccessibilityWatch?

private func watchAccessibility(_ guest: GuestClient, display: Int) {
  guard !closing, accessibilityWatch?.display != display else { return }
  accessibilityWatch?.stop()
  accessibilityWatch = AccessibilityWatch(guest: guest, display: display, input: input)
  accessibilityWatch?.setPaused(paused)
}
```

These lines sit in the indicated methods.

```swift
// At the end of init, after the input view is in the window.
if index == 0 { watchAccessibility(GuestClient(runtime: runtime), display: 0) }

// In launch, after guest.launch succeeds and the cancellation check passes.
self?.watchAccessibility(guest, display: display.id)

// In setPaused, after assigning paused.
accessibilityWatch?.setPaused(value)

// In windowWillClose, just after setting closing.
accessibilityWatch?.stop()
accessibilityWatch = nil
```

`InputView` forwards children, hit tests and focus through a weak delegate.
Adding children alone would leave AppKit hitting the video view and reporting
the first responder as the focused element. The hook exposes a group while
attached, with the Android tree first and native status content after it. A key
pressed before typing is allowed makes VoiceOver say how to start, once each
time the window gets the keyboard.

Android has one keyboard, and every action except its own accessibility focus
[moves that keyboard](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AbstractAccessibilityServiceConnection.java#2341)
to the display of the view. So a window acts only while it is the key window,
has no sheet and takes input. Otherwise keys typed in one Mac window could land
in the app of another. A press, an edit or a custom action brings the window
forward first, as a click does. Reveal and focus never do, because VoiceOver
sends them as its cursor moves. The queue checks again before each request.

A successful field focus or press lets the key window take keyboard events
once the snapshot shows input focus on the same proxy. Either can arrive
first. Android skips unchanged snapshots, so an already focused field can
use the cached focus immediately. Losing field focus, losing the key window,
pausing or clearing the watch revokes that permission. A normal mouse click
still works independently.

## Mapping

| Android | AppKit |
| --- | --- |
| window, group, unknown | AXGroup inside the real Mac window. Window nodes have no actions. |
| dialog | AXGroup with AXApplicationDialog |
| button, popup | AXButton, AXPopUpButton |
| checkbox, switch | AXCheckBox, with AXSwitch for a switch |
| radio, tab, tabs | AXRadioButton, AXRadioButton with AXTabButton, AXTabGroup |
| text, heading | AXStaticText with text in AXValue, AXHeading |
| textField, textArea | AXTextField, AXTextArea with AXSecureTextField for passwords |
| image, link, web | AXImage, AXLink, AXWebArea |
| slider, progress | AXSlider, AXProgressIndicator with min, max and current value |
| list, grid, cell | AXList, AXTable, AXCell with counts, index ranges and cell lookup |
| scroll, toolbar | AXScrollArea, AXToolbar |
| menu, menuItem | AXMenu, AXMenuItem |
| label | AXTitle on named controls, AXDescription on containers |
| hint, help, state | Placeholder, help and value description |
| checked, expanded, selected, enabled | Numeric value 0, 1 or 2, expansion, selection and enabled state |
| selection | UTF-16 offsets converted to a location and length |
| click, longClick, increment, decrement | AXPress first, AXShowMenu, AXIncrement, AXDecrement |
| focus, a11yFocus | Keyboard focus and AXScrollToVisible respectively. Revealing a view never grants typing. |
| scroll actions | Page actions and named custom actions for VoiceOver |
| setText, setSelection | AXValue and AXSelectedTextRange setters on fields |
| expand, collapse, dismiss, custom | Expansion setter and named actions. Custom requests carry only the id. |

See Chromium's [Mac accessibility implementation](https://github.com/chromium/chromium/blob/main/ui/accessibility/platform/ax_platform_node_cocoa.mm)
for the press order, table role and naming conventions.

## Guest behavior

- A truncated snapshot can contain a shortened value. The guest gives no
  per-field flag. Disable `setText` on all fields in that snapshot and check
  again before sending queued edits. A complete snapshot restores the setter
  where Android offers it. Selection within the visible prefix and ordinary
  keyboard input still work. A per-value flag from Android would let complete
  fields stay writable when a different node caused truncation.
- Android masks even revealed passwords, including ordinary fields that use
  `textVisiblePassword`. Keep the secure subrole and the supplied bullets.
  Selection offsets are sorted UTF-16 positions within the supplied text.
  An absent range leaves the current value and endpoints unknown.
- Compose can report a switch or tab through a localized description. The
  guest recognizes English and otherwise picks a fallback role. Keep that
  role. Leave a separate label view in traversal order. Only the guest can
  reliably supply localized roles or link a label to its field.
- Only `announce` events trigger speech. The guest compares live regions.
  It omits general Android announcements that may contain keyboard input.
  Never log nodes, action payloads, announcements or free-form guest errors.

## Threading and bounds

Socket reads and JSON decoding run on a dispatch worker. A watch waits for
the main actor to apply each event. Only the main actor touches the mirror
and AppKit. Getters read local state. Frames use the current aspect-fitted
`InputView.pictureRect` in screen points and flip Android's Y axis. Android
already rotates the bounds. The Mac turns the window and updates
`input.pictureSize` on the first new frame. Use that size directly. The
panel dimensions in `displays` ignore rotation. No window move or resize
needs another snapshot.

The picture's size is not the touch size. A covered window keeps its last
picture and sets `input.sourceSize` to zero until the next frame, so that
touches wait. Frames placed by that size would all collapse to nothing, and
VoiceOver can read a window that is covered. `pictureSize` stays until the
display itself goes away.

Android assigns ids for the session. Keep a proxy for each reachable id
within a watch. A new watch restarts sequence numbers and may belong to a
new session, so discard old proxies on disconnect. Post changes after
replacing all relationships. A removed proxy loses its data and cannot act.
Lock and disconnect clear the tree and cancel edits and speech. Send actions
in order, one in flight per display, with no queue cap. Only snapshot changes
trigger value notifications. A 150 ms debounce keeps the last announcement
in a burst and retains high priority if any message requested it.

The transport uses the existing 1 MiB request and 16 MiB reply bounds.
Android reads up to 6,000 views at depth 100. Each snapshot holds up to
1,500 nodes at depth 32, with 4 KiB per UTF-8 string and a 1 MiB text budget.
Each custom action costs another 40 bytes. After 100,000 numbered views the
guest keeps ids only for views still shown. It never reuses a number.

Android waits at least 100 ms between reads and checks again after 500 ms
of quiet for animation changes. Idle watches check the lock and connection
every second. The service waits up to 10 seconds to connect and 5 seconds
to disconnect. The Mac adds no node cap, polling or snapshot throttle.
The test suites allow one minute per test to catch stalled reads.

## Checks on a Mac

1. Start Android with both features off. Check that the guest service is off.
   Turn on VoiceOver. Read the permission sheet and refuse. Reopen an app,
   pause, resume and restart. Verify there is no second prompt, tree or action.
   Allow sharing from Settings. Open two apps and Android System, then close
   one app. Check that one session serves all three displays. Repeat with only
   Switch Control and check a second instance asks separately.
2. Navigate with VoiceOver and Switch Control. Check frontmost dialogs,
   headings, tables, mixed switches, tabs, sliders, menus and custom actions.
   Verify that an unrelated update leaves the VoiceOver cursor in place.
3. Focus or press a field without clicking. Type, select an emoji, replace it
   and move to another window. Check the typing destination. Confirm a password
   exposes only bullets. Inspect logs for unintended content.
4. Move between screens, resize, enter full screen and check the pointer
   against both edges of the video. Letterbox bars must miss Android nodes.
5. Verify focus, selection, value and layout changes. Check that a burst of
   announcements speaks the last message. Lock Android during a burst and
   confirm the old tree and speech disappear. Unlock and check the new tree.
6. Pause, resume, reopen an app and restart the guest. Test an older guest.
   Leave Switch Control on while turning VoiceOver off. Turn off the last
   feature and confirm all watches close and Android disables the service.
7. With VoiceOver on, turn off the service in Android Settings. Verify the
   tree, queued actions and announcements disappear. Drop the socket and
   restart. Check that sharing stays off until you allow it again in Emulatte
   Settings. Repeat with another Android service enabled. Check that it stays
   enabled. A socket loss alone should reconnect. Rotate a window and check
   the corners and hit targets again.
8. With permission saved, quit the manager. Turn off VoiceOver and Switch
   Control. Start Android and withdraw permission from Settings. Turn on
   VoiceOver. Check sharing stays off, with no prompt or new Android service.
   Repeat with an attached guest and confirm other instances keep their choices.
9. Open a field longer than 4 KiB. Verify that AXValue is read-only and
   keyboard edits preserve the unseen suffix. Try a revealed password,
   a localized Compose switch and a field with a separate label.
