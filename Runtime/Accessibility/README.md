# Android accessibility on Mac

## Ownership

The manager publishes a `SessionRecord` before it wakes launchers. It stays
alive when the last app window closes. Keep a single `AccessibilitySession`
there. A launcher can exit at any time, so it must never own the service.

Each window already has a direct route to the guest socket. Its process owns
the AppKit objects, opens one `AccessibilityWatch` and sends actions on that
display. Android System uses display 0 in the manager. An app window follows
the logical Android id on its leased port. That id can change on reconnect.

## Permission and privacy

With Android running, open **Emulatte > Settings… > Android accessibility**.
Turn on VoiceOver or Switch Control. The manager asks once for each Android
instance. The question shows its name and short ID. For **Running engine**,
it shows the guest’s short ID instead. Choose **Don’t Allow** to keep
sharing off. To change your mind,
use **Share Android Text and Controls…** or **Stop Sharing Android Text and
Controls** in Settings.

You can withdraw a saved permission after restarting the manager with both
Mac features off. Both **Android Runtime** and **Sharing** show the same
choice. With Android running, Settings checks an existing choice against
`a11y.status` without opening the service or showing a permission sheet.
An attached guest must identify itself before Settings can match a choice.
If Android reports that the check is unavailable, the manager keeps the
choice and retries while the page is open.

While Android is unlocked, macOS can read text and use controls, including
in windows that block screenshots. Opening the notification shade on Android
System can expose private notifications, even when notification mirroring
is off. Screenshots and recording stay disabled. The prompt, Settings and
logs contain no window text. On images that allow a swipe lock, dismiss it before sharing.
If Android cannot check the lock, the guest withholds the tree.

The manager first asks for `a11y.status`. This returns only a guest instance
UUID, a permission revision and, when supported, revocation and service
status flags. The service can be disabled during normal idle time or while
starting. Only a changed revision or a revocation withdraws an allowance,
even when Android still lists the service as enabled. Turning VoiceOver or
Switch Control back on cannot override a withdrawal or trigger another
prompt. Choose **Share Android Text and Controls…** to ask again with the
current revision.

The Mac stores the decision under the guest UUID and the managed instance
UUID. Attached guests use their own guest UUID in a separate namespace.
A managed instance can get a new guest UUID after a disk change. It stays
off if the manager already asked about that instance. Opening the same
guest through the other connection mode also leaves sharing off until you
approve it there. Neither change triggers another automatic prompt. A prompt
interrupted by pause, quit or turning both features off counts as a refusal.

Stop Sharing clears earlier allowances for the selected instance, including
attached guests the manager has seen on its disks. For an attached guest,
it clears allowances with that guest UUID. A second managed instance keeps
its own choice when you stop sharing on the first one.

After Android pauses, an app can restart on a different screen. Rarely,
VoiceOver then reads a control as a secure field with bullets. Android
reused the numbers of a password field, so the guest hides the control’s
text. Close the app from Android’s recent apps and open it again to start a
fresh task, or restart Android. **Stop Sharing** keeps password marks so a
password that is still revealed stays hidden when sharing resumes.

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
watch or busy or unavailable service after one second, with no attempt limit.
After three consecutive connection failures Settings shows recovery steps.
An explicit unavailable reply shows them immediately. While both features
are off, Settings only retries a status lookup while the page is open.
Removing the service in
Android Settings changes the guest’s saved revision, even if the socket
breaks before the Mac receives `revoked`. That stops automatic reconnection.
Use Emulatte Settings to allow sharing again. An older guest, an unrecognized
rejection or a malformed reply leaves sharing off. Only a confirmed unsupported
operation prompts advice to update the guest. There is no legacy fallback.

When you choose **Go Back**, the manager suspends saved allowances for
that instance before the engine can switch disks. It restores them only
if the engine gives a recognised refusal and reports the same pending and
previous disks. An interrupted command leaves sharing off.
An automatic return from an unused disk keeps the existing choice.
Before restoring a backup or changing disks outside Emulatte, stop sharing
in Emulatte Settings. You can withdraw permission for the selected local
instance while Android is stopped. An attached guest must be connected so
that Emulatte can identify it. The manager cannot see a revocation that
happened on a disk you replaced while it was disconnected.

## Wiring

`LibraryModel.swift` creates the manager’s session in `session.onReady`
before the `ownsEngine` guard. The session uses the library window for its
permission sheet. `RuntimeView.swift` shows the decision and Settings buttons.
`session.onPause` calls `setPaused`. `session.onStop` stops and releases the
session. The window’s watch cannot grant permission.

`DisplayWindow.swift` follows `displays.watch` for each window, including
Android System. A snapshot must map the port to exactly one logical id and
that id to exactly one port. A reopen on the same display keeps its watch.
If the id changes, disappears or becomes ambiguous, or the display stream
disconnects, the window stops the old watch and text session. It drops
queued input and waits for a confirmed mapping before attaching again.
A late launch reply cannot override a newer snapshot. On older guests
without display watches, the app uses the id confirmed at launch and
Android System uses display 0.

`InputView` forwards children, hit tests and focus through a weak delegate.
Adding children alone would leave AppKit hitting the video view and reporting
the first responder as the focused element. The hook exposes a group while
attached, with the Android tree first and native status content after it. A key
pressed before typing is allowed makes VoiceOver say how to start, once each
time the window gets the keyboard.

Android has one keyboard, and every action except its own accessibility focus
[moves that keyboard](https://android.googlesource.com/platform/frameworks/base/+/refs/tags/android-17.0.0_r2/services/accessibility/java/com/android/server/accessibility/AbstractAccessibilityServiceConnection.java#2341)
to the display of the view. So a window acts only while the app is active,
the window is key, no sheet is open and the input view is first responder.
Otherwise keys typed in one Mac window could land in the app of another.
A press, an edit or a custom action can bring the window forward first,
as a click does. Reveal and focus never do, because VoiceOver sends them
as its cursor moves. The queue checks again before each request.

Moving the VoiceOver cursor never clicks a field or enables typing. An
explicit AXPress uses Android's click action, or focus if that is all the
field offers. Android must accept the press and report input focus on the
same enabled field. Either can arrive first. The text session then waits
for Android to confirm the editor on that display with the same password
status. Passwords also require secure event input. Losing the field, editor
or keyboard cancels permission. A mouse click still works independently.

Editing a field that contains a link can give the field a new number.
Android identifies the previous number in the next snapshot so typing
can continue in the same focused, enabled, non-password field. This does
not carry over a pending press, a queued edit or a link action. If the
guest omits the previous number, press the field again to resume typing.

## Mapping

| Android | AppKit |
| --- | --- |
| window, group, unknown | AXGroup inside the real Mac window. Window nodes have no actions. |
| dialog | AXGroup with AXApplicationDialog. Android does not report modality. |
| button, popup | AXButton, AXPopUpButton with the guest label as its title |
| checkbox, switch | AXCheckBox, with AXSwitch for a switch |
| radio, tab, tabs | AXRadioButton, AXRadioButton with AXTabButton, AXTabGroup with its tab children in AXTabs |
| text, heading | AXStaticText with text in AXValue, AXHeading with text in AXTitle and no level |
| textField, textArea | AXTextField, AXTextArea with AXSecureTextField for passwords |
| image, link, web | AXImage, AXLink, AXWebArea |
| slider, progress | AXSlider, AXProgressIndicator with min, max and current value |
| list, grid, cell | AXList, AXTable, AXCell with rows, columns, index ranges and cell lookup |
| scroll, toolbar | AXScrollArea with its children in AXContents, AXToolbar |
| menu, menuItem | AXMenu, AXMenuItem |
| label | AXTitle on named controls, AXDescription on containers |
| hint, help, state | Placeholder, help and value description. Help gives the field error first, then the tooltip if it differs |
| checked, expanded, selected, enabled | Numeric value 0, 1 or 2, expansion, selection and enabled state |
| selection | UTF-16 offsets converted to a location and length |
| text navigation | Each UTF-16 index maps to a whole composed character. Lines end at explicit newlines. Android sends the control frame but no visible character range or character bounds, so the bridge omits both text geometry attributes. |
| click, longClick, increment, decrement | AXPress, AXShowMenu, AXIncrement, AXDecrement |
| focus, a11yFocus | Keyboard focus and AXScrollToVisible respectively. Neither cursor action grants typing. |
| scroll actions | Page actions and named custom actions for VoiceOver |
| setText, setSelection | AXValue and AXSelectedTextRange setters on fields |
| expand, collapse, dismiss, custom | Expansion setter and named actions. Custom requests carry only the id. |

AppKit [gives method-based actions precedence](https://developer.apple.com/library/archive/documentation/Accessibility/Conceptual/AccessibilityMacOSX/index.html).
Use the action methods and selector checks for standard actions. Only reveal
and page scrolling need the older action names because AppKit has no matching
methods.

Android sends visible items with their positions and optional header IDs.
Include all positions covered by a span and skip gaps. An item with only a
row has no column or two-dimensional lookup. Counts use the greater of the
guest total and the end of the last supplied range. Keep the original child
order for ordinary navigation.

Expose explicit row and column headers on the table and resolve each cell's
IDs within its own table. The role description names the row header, column
header and one-based position without replacing the cell's name or value.
Use only totals reported by Android. Ignore missing, private or mismatched
headers. Older images omit these fields and keep their original speech.

Build rows and columns separately when AppKit first asks for each array.
Update any axes VoiceOver may still hold when a new snapshot arrives.
The guest can send one cell spanning billions of positions. If a table covers
more than 6,000 distinct rows or columns, stop after the first 6,000 to avoid allocating
an object per position. The threshold is the snapshot node limit, so only a
spanning cell can exceed it.
Counts and direct cell lookup still work. A high index alone costs one entry.

Each Android window with a heading flag offers AppKit’s
[Heading rotor](https://developer.apple.com/documentation/appkit/nsaccessibilitycustomrotor/rotortype/heading).
It targets the original controls in reading order. A heading button remains
a button. For an unnamed heading container, use the first nonblank static
text or heading in its subtree as the rotor label. Leave the target in place
and let AppKit describe it if no text is available. Android sends no heading
level. Include plain AXHeading nodes in the same search and leave older
snapshots without flags unchanged.

The [Landmark rotor](https://developer.apple.com/documentation/appkit/nsaccessibilitycustomrotor/rotortype/landmark)
lists each named pane or container once. If a node has two different titles,
read the pane title first, then the container title. Neither rotor changes
an existing label. An unnamed group uses its container title as its label
during ordinary navigation. Both rotors skip password nodes and mark
incomplete results.

## Fields and inline links

VoiceOver’s [Item Chooser](https://support.apple.com/guide/voiceover/item-chooser-vo2724/mac)
already finds controls and links. Apple describes the
[Web Rotor](https://support.apple.com/guide/voiceover/change-what-the-voiceover-rotor-shows-vo15219/mac)
for webpages. Android windows use AXGroup. For their native content, offer
AppKit’s [Text Fields](https://developer.apple.com/documentation/appkit/nsaccessibilitycustomrotor/rotortype/textfield)
and [Links](https://developer.apple.com/documentation/appkit/nsaccessibilitycustomrotor/rotortype/link)
rotors. Leave AXWebArea and its descendants to web navigation.

Text Fields includes single-line and multiline fields. Use the label, hint
or Mac role name, in that order. Never search entered text. Links follows
AXChildren order, including each existing inline link after the parent’s
Android children. Both lists skip passwords. Keep spans in editable fields
and actions without a link child out of Links. A jump moves the cursor.
Press the target separately to type or open a link.

Use the guest’s role description for speech. The Android role still determines
the AppKit control and its actions. For a field with an error, add “invalid”
and the error to the spoken role. Limit the error there to 200 characters,
including an ellipsis if needed. Keep the full error and tooltip in Help.
Resolve only the direct label in the current tree. Omit the title element
when Android has already copied its text into the field’s label.
Text fields and text areas cannot label another control. On older guests
the Mac drops references to those editors and removes a field label that
matches the referenced editor’s name, value or hint.

The **Form errors** rotor lists fields with an Android error in reading order
within the current window. Each entry uses the field label or hint followed
by the same error spoken on the field. If both are blank, use the error alone.
Skip password fields and never use the entered value as a name. A jump
targets the original field. Press it to start typing. The rotor disappears
when Android clears the last error in that window.

Each inline link needs a matching action and a nonempty UTF-16 range inside
the value. Examine only the first 1,024 spans in guest order, including
invalid spans. A node offers at most 128 links in reading order, 64 as
children and 64 more in Actions. When the guest sends more than 1,024 spans,
keep named commands and app actions, omit the extra link actions from the
menu and mark the node incomplete. If an endpoint splits a character, include
the whole character in the link text and keep the original action ID.
Skip spans longer than 4,096 UTF-16 units before or after widening.
Provide up to 64 link children per node, in reading order. Where links
overlap, the attributed text points to the later child.
Both links remain available as children and in Actions within the limits.
Each link uses the view’s frame because Android supplies no character bounds.
Hit testing still targets the view. A whole-text link normally arrives as
one link control.
A single span covering an entire static text value stays in Actions without
adding a second navigation stop. A partial span that widens to the whole
value still gets a child, so VoiceOver may repeat the paragraph.

Keep up to 64 Actions menu entries per node, including on older guests.
Reserve named commands first, then take app actions in guest order. Use
spare slots for links without children first, then for the remaining links
as a fallback. Native actions such as Press and Increment stay available.
Password nodes have no Actions menu entries. If a menu or link limit omits
entries, the role says “incomplete”. These limits leave the value intact.

## Guest behavior

- When a node reports truncation, prefix AppKit’s role description with
  “incomplete” so the warning is available even with hints off. AXHelp starts
  with “Some content was omitted.” The guest might have cut a value, a label
  or an action. Keep the label and AXValue unchanged and refuse both
  replacement and selection on that node.
  Older guests mark only the snapshot, so a truncated snapshot still disables
  replacement on every field. Other fields allow selection within the
  supplied text. Recheck queued edits before sending. Ordinary keyboard
  input still works.
- The guest masks recognised passwords and fields that use `textVisiblePassword`.
  It remembers password fields across reconnects while the guest process lives.
  A field first seen revealed can reach the Mac as plain text.
  Keep the secure subrole and the supplied bullets.
  Selection offsets are sorted UTF-16 positions within the supplied text.
  An absent range leaves the current value and endpoints unknown.
- For Compose views with a role description, the guest recognises a switch
  by its checkable state and a tab by selection, a click or a collection item.
  This works with localised descriptions. Other views, including older Compose
  versions, are matched by the English role names.
  An unnamed field can take its visible label's description or text. Keep the
  separate label view in traversal order.
- Only `announce` events trigger speech about live regions. The window must
  have the keyboard both when the event arrives and when it speaks. Losing
  the keyboard cancels pending speech and its priority.
  The guest omits general Android announcements that may contain keyboard input.
  Never log nodes, action payloads, announcements or free-form guest errors.

## Threading and bounds

Socket reads and JSON decoding run on a dispatch worker. A watch waits for
the main actor to apply each event. Only the main actor touches the mirror
and AppKit. Getters read local state. Android reports bounds in the current
screen orientation. The video shows the panel in its physical orientation.
Use the rotation from `displays.watch` to map bounds back to the panel,
just as Android does for the text caret. Scale to the aspect-fitted
`InputView.pictureRect` in screen points and flip the Y axis. While a new
panel mode and the picture size disagree, return empty frames and no hit.
A new mode, rotation or picture size prompts AppKit to read the frames
again. A window move or resize needs no new snapshot.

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

## Snapshot limits

Android reads up to 2,500 views at depth 100. It visits windows front to
back, so a separate dialog on top comes before the app beneath it. Android
sends up to 2,500 nodes at depth 101, with 16 KiB per UTF-8 string and a 1 MiB
text budget. An older guest stops at 1,500 nodes, depth 32 and 4 KiB.
Each custom action costs another 40 bytes. After 100,000
numbered views the guest keeps IDs only for views still shown. It never
reuses a number.

The Mac spends each budget in guest order, starting with the roots, then
nodes in the order sent. Windows share the budgets. The Mac keeps the
prefix that fits. When it cuts a snapshot, VoiceOver says “incomplete” on
affected nodes, or on the first retained root for omitted roots or nodes.
If no root survives, the Mac view reports “incomplete” on its own group.
Whole-field replacement stays off throughout that snapshot. The affected
fields also refuse selection edits. Ordinary typing still works.

| Input or operation | Previous Mac limit | Current Mac limit | Reason and effect |
| --- | --- | --- | --- |
| Request and reply | 1 MiB and 16 MiB | Unchanged | Reject a frame outside the transport bounds before reading its body. |
| Nodes | None | 6,000 | Bound the number of elements. Later nodes are unavailable. |
| Root and child IDs combined | None | 6,000 | Repeated references also cost traversal work. Later branches may be missing. |
| Reachable levels, root at one | None | 128 | Stop descending at the last retained parent and mark it incomplete. |
| Display text and action labels | None | 16 KiB per string, 6 MiB total in UTF-8 | Keep whole characters. Discard selections and links past the retained UTF-16 length. |
| Named actions | None | 60 per node, 90,000 examined per snapshot, 64 UTF-8 bytes per name | Commands have their own allowance. Skip longer names whole so they cannot trigger a different command. |
| Custom actions including links | None | 105,000 total | Excess custom actions cannot displace named commands. Labels share the display text budget. |
| Selection | Any length, only pairs used | Read up to 8 integers | Ignore an oversized selection instead of treating its first two numbers as a selection. |
| Inline spans examined | 1,024 per node at presentation | 1,024 per node at decode, 105,000 total | Charge invalid spans too. Exceeding either limit marks the snapshot incomplete and disables whole-field replacement throughout it. |
| Value with links | 8,192 UTF-16 units | 16 KiB in UTF-8, as for any string | The old limit bounded walks through one very long character. The Mac now walks the whole text once, wherever its spans start and end, so a long text keeps its links. |
| Link length | 4,096 UTF-16 units | Unchanged | Skip spans too long before or after widening. |
| Link children and Actions menu | 64 each per node | Unchanged | Give named commands priority. Extra links may be available only in Actions. |
| Header repeated in a cell description | Full received text | 100 characters per header | Keep repeated speech brief. Move to the header to hear its full text. |
| Spoken field error | 200 characters | Unchanged | Keep the rest of the retained error in Help. |
| Table rows and columns | 1,500 occupied positions per dimension per table | 6,000, the node limit | A table keeps its rows however long it is. Only spanning cells can cover more. Stop after the first 6,000. Numeric counts and direct cell lookup remain available. |

Each watch decodes one reply off the main thread, then waits for the main
thread to apply it before reading the next frame. Separate displays can
decode concurrently. Android folds a burst of changes into one pending
read and checks again after 500 ms of quiet for animation changes. Each
watch waits at least 100 ms between reads, normally as long as the last
read took up to 1 second. The watch that handled a click, custom action
or first confirmed Mac edit on an ordinary input connection can read
once after 100 ms. Idle watches check the lock and connection
every second. The service waits up to 10 seconds to connect and 5 seconds
to disconnect. The Mac adds no polling or snapshot throttle.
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
3. Move the VoiceOver cursor onto a field in another window. Check that the
   window stays in the background. In the key window, verify that focus alone
   leaves typing off. Press a field, type and switch windows. Confirm that
   the next window waits for a click or press and recognised passwords show only bullets.
4. Move between screens, resize, enter full screen and check the pointer
   against both edges of the video. Letterbox bars must miss Android nodes.
   Check the corners at each quarter turn and after the first frame of a
   new display mode.
5. Verify focus, selection, value and layout changes. Check that a burst of
   announcements speaks the last message. Switch windows during a burst
   and check that pending announcements stay silent. Lock Android and
   confirm the old tree disappears. Unlock and check the new tree.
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
9. Try a revealed password, a localized Compose switch and a field with a
   separate label.

## To verify with VoiceOver

1. Move the VoiceOver cursor to a deeply nested control in an Android window
   with headings and named panes. Press VO-U. Do Headings and Landmarks both
   appear? Compare with the rotor at the window root, where the bridge
   provides both lists. Jump to a named pane and a named container.
2. Press VO-Command-H. Check which headings it finds and record any level
   VoiceOver speaks. Android supplies no level. Use Headings to jump to a
   heading button and press it.
3. Turn hints off. Read a field, static text and a button whose strings each
   exceed 16 KiB. Record whether VoiceOver says “incomplete” for each role.
   Check help for the omission notice. Verify accessibility cannot replace
   or select the field’s text and keyboard edits preserve the unseen suffix.
4. In Headings, find a group whose only text is in its children. Check that
   the first text names the entry and the jump lands on the group. Outside
   the rotor, visit an unlabelled group with a container title and listen
   for that title.
5. Open a dialog over the app. Check which window’s headings and landmarks
   appear, where jumps land and where focus returns on dismissal. Lock
   Android and check that both lists clear.
6. In the Android tree lab, find “📖 Read help or terms”. Try Links in the
   VO-U rotor, then navigate with VO-Right Arrow and VO-Shift-Down Arrow.
   Press “terms” with VO-Space and check for “Opened terms”. Repeat with
   VO-Command-Space on the paragraph to use the Actions menu. Record which
   paths reach each link and whether VoiceOver repeats a whole-text link.
7. Move directly to the postal code field. Listen for “Postal code” once
   and the value “123”. Check that the separate label is still reachable.
   With hints off, listen for “invalid” and “Too short”. Read Help with
   VO-Shift-H and check for “Too short. Enter four digits”. Turn hints on
   and record whether VoiceOver repeats the error automatically.
8. Check that “Changer” still works as a switch and “Onglet” as a tab.
   Verify that a password field offers no app actions or links.
9. In the tree lab, press VO-U and find **Form errors**. Search for “short”.
   Check that “Postal code, Too short” takes you to the original field and
   that typing still requires a press. In a form with two errors, correct one
   and check that only the other remains. Correct both and check that the
   rotor disappears. Try a second window and verify its errors stay separate.
10. In the tree lab, compare VO-I with VO-U. Check for one Text Fields list
    and one Links list at the window root and from within a paragraph.
    Try both directions. Search for “Postal code”, then “123”. Only the
    label should match in Text Fields. Jump to “terms” without opening it,
    then press VO-Space. In a WebView, check for missing or repeated entries
    with the corresponding Web Rotor options on and off.
11. In a field containing “x👩🏽‍💻é”, read by character in both directions.
    Check that the emoji and accented letter each take one step. Replace
    the emoji with a single letter and repeat. In a password field check
    that only the supplied bullets are available.
