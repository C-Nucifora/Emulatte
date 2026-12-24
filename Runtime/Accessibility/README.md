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

Both processes observe the VoiceOver and Switch Control properties of
`NSWorkspace` with KVO. Either setting enables the streams. Turning off both
cancels the tasks and shuts down their sockets. The session socket keeps
Android's service enabled. Pause and shutdown close it too. A watch can start
before the manager connects. On a disabled watch, busy or unavailable service,
or lost connection, retry after one second. Stop on an unknown operation,
an unrecognized rejection or a malformed reply.

## Wiring

The call sites below still need to be added when integrating the player.
Import `AccessibilityBridge` in both files.

In `LibraryModel.swift`, store the session next to the notification relay.
Connect before the `ownsEngine` guard so an attached guest works too.

```swift
private var accessibilitySession: AccessibilitySession?

// In session.onReady, after guard let self.
self.accessibilitySession?.stop()
self.accessibilitySession = AccessibilitySession(guest: record.guest)

// In session.onPause.
self?.accessibilitySession?.setPaused(paused)

// In session.onStop.
self?.accessibilitySession?.stop()
self?.accessibilitySession = nil
```

In `DisplayWindow.swift`, add the property and method below. Keep the watch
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

Use these lines in the indicated methods.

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
attached. It falls back to AppKit for native status content.

A successful field focus or press and a snapshot showing input focus on the
same proxy let the key window's input view take keyboard events. The reply
and snapshot can arrive in either order. Losing field focus, losing the key
window, pausing or clearing the watch revokes that permission. A normal mouse
click still works independently.

## Mapping

| Android | AppKit |
| --- | --- |
| window, group, unknown | AXGroup inside the real Mac window |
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
| focus, a11yFocus | Input focus for fields, accessibility focus for other controls |
| scroll actions | Page actions and named custom actions for VoiceOver |
| setText, setSelection | AXValue and AXSelectedTextRange setters on fields |
| expand, collapse, dismiss, custom | Expansion setter and named actions. Custom requests carry only the id. |

See Chromium's [Mac accessibility implementation](https://github.com/chromium/chromium/blob/main/ui/accessibility/platform/ax_platform_node_cocoa.mm)
for the press order, table role and naming conventions. The guest supplies
password bullets and generates announcements for live regions. Do not log
nodes, action payloads, announcements or free-form guest errors.

## Threading and bounds

Socket reads and JSON decoding run on a dispatch worker. A watch waits for
the main actor to apply each event. Only the main actor touches the mirror
and AppKit. Getters read local state. Frames use the current aspect-fitted
`InputView.videoRect` in screen points and flip Android's Y axis. No window
move or resize needs another snapshot.

Keep one proxy per reachable id within a watch. Post changes after replacing
all relationships. A removed proxy loses its data and cannot perform actions.
Lock and disconnect clear the tree and cancel edits and speech. Send actions
in order, one in flight per display, with no queue cap. Only snapshot changes
trigger value notifications. A 150 ms debounce keeps the last announcement
in a burst and retains high priority if any message requested it.

The transport uses the existing 1 MiB request and 16 MiB reply bounds. The
guest sends up to about 1,500 nodes per snapshot at intervals of at least
100 ms. The Mac adds no node cap or snapshot throttle. The test suites
allow one minute per test to catch stalled reads.

## Checks on a Mac

1. Start Android with both features off. Check that the guest service is off.
   Turn VoiceOver on, open two apps and Android System, then close one app.
   Check that the manager holds one session and each window shows its own tree.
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
