# macOS window smoke test

**The window walks use the account’s real Emulatte preferences.** A temporary
home does not isolate the macOS preferences service. Use a disposable account.
Outside GitHub-hosted runners, `run.py` requires
`EMULATTE_SMOKE_USE_REAL_PREFERENCES=1` and refuses to run removal.
Removal clears the account’s Emulatte preferences. It requires the
`runner` account, `GITHUB_ACTIONS=true`, `RUNNER_ENVIRONMENT=github-hosted` and
`EMULATTE_SMOKE_REMOVE_DATA=1`. Only the app window step sets the last flag.

[UI smoke](../../.github/workflows/ui-smoke.yml) runs on GitHub's hosted
`xcode-27` image for pushes to `main`, `work/batch-*` and `work/train-*`, and for pull requests.
For other branches, dispatch the workflow on the commit you want to test.
The [path filters](../../.github/workflows/ui-smoke.yml) cover the Mac app,
runtime, shared code, package manifest, build script, workflow and related tests.
A work branch push can skip the Mac job if the branch has no relevant changes.
Use a disposable runner with a logged-in desktop. The test opens real windows
and uses the session's Launch Services and distributed notifications.

## First launch from the disk image

[Package](../../.github/workflows/package.yml) runs [packaged_setup.py](packaged_setup.py)
on a separate hosted Mac with no Emulatte settings or data. It launches the
ad hoc app directly from the read-only disk image with its bundled manifest
address. The test opens Android Runtime from Applications, checks the folder
choice after the download check fails, brings the library forward and
changes the suggested 64 GB to 128 GB. After quitting and reopening the
app, it checks the saved choice. Neither launch should create an Android
instance, disk or session.

The next two launches use the ad hoc app's local test source and a copy
of the public key from its bundle. The release packager makes nine small
test images with both compressed data and zero-filled regions. The test
adds a space to a copy of the signed manifest and expects a signature
error with **Download Android** disabled. It restores the signed bytes,
clicks **Check Again** and installs the offered release. It checks the
saved manifest and signature, all nine file hashes and the selected
instance before and after relaunch. **Start Android** must be available
without creating disks or a session. Ordinary launches must keep the
128 GB choice with no test images or instance selected.

On a public repository, run **Package** manually with `https_setup` selected
to test a successful download. This run embeds the address and public key
of a [signed fixture](../Fixtures/https-setup) at the exact commit under test.
It opens the mounted app twice without changing its download settings.
On the first launch, the app downloads and installs the fixture over HTTPS.
On the second, it must select the same instance. Both checks require all
nine files in the ordinary store. This run skips the artifact upload.

These images cannot boot. The test leaves Finder activation, Gatekeeper
and a real Android start to the [first-run checks](../../Docs/FirstRun.md).

## What runs

First, [virtual_windows.py](virtual_windows.py) runs the separate
[virtual window probe](../../Android/GuestService/vdm/Host.md#mac-window-probe)
with a synthetic guest. When both AppKit views have drawn, the probe waits
for foreground activation if needed. The hosted driver selects that process
by PID. The probe checks focus, input, resize and close against the guest's
command trace. This step uses no VM and saves no pictures.

Next, [SurfaceProbe](../SurfaceProbe/WindowCheck.swift) opens a native window.
A separate process supplies synthetic frames through the IOSurface broker.
The check waits for the first picture at 640×400, resizes to 480×480 and
checks that the first layer stays visible until its replacement draws.
The hosted Mac reports zero Metal presentation times. At each size the
probe checks the visible layer and samples the centre of its own window
with `screencapture -l`. The first pattern is blue and the second green,
so stretching the old layer cannot pass. The probe deletes each temporary
image after reading it. Away from the hosted runner it requires a positive
Metal presentation time instead and captures nothing. Both layers must
detach by the end. Falling back to the frame ring fails the check.

With `--input`, [accessibility_walk.py](accessibility_walk.py) first opens
[AccessibilityWindowProbe](../AccessibilityWindowProbe/Probe.swift). It feeds
two synthetic snapshots to the same input view and accessibility tree as the
player. The external [driver](AndroidWindow.swift) checks the table’s rows,
columns, totals, cells and headers. It checks each frame against the scaled
picture, asks which element has focus and hits a point inside a spanning cell.
It reads the attributed text, character count, Unicode characters, lines,
a known word range, an inline link and a field with an error. The second snapshot omits
the table header keys. Only the header references and added description
should disappear. Closing the input pipe closes the window and the walk
checks for a normal exit.

This check uses no guest session and leaves the player's sharing rules alone.
On a Mac with VoiceOver and real Android apps, check the following by hand.

1. Change the screen. Does VoiceOver notice the new snapshot on its own,
   and does its cursor stay on a control that survived the change?
2. Navigate by word and try the link, field and error rotors. Check which
   items VoiceOver visits and in what order.
3. Move keyboard focus to a field and type. Check which field receives the text.
4. Press a control and invoke a custom action. Check the result in Android.
5. Listen for repeated headers and errors. Check what appears on a braille display.

The workflow builds the release app with [Tools/build-macos.sh](../../Tools/build-macos.sh).
The Swift helper compiles the same launcher sources with the package's debug
notice lookup so it can sign bundles from the checkout. Python starts the
manager and Lime directly to control their environment and collect their exit
status. The driver opens Plum through Launch Services, as the library does.

The manager and launchers share a temporary `HOME` and `CFFIXED_USER_HOME`.
The driver supplies a managed configuration through the argument domain of
`UserDefaults`. It creates nine tiny image files for the engine's first start.
The manager starts [avo-vmm](avo-vmm), an executable Python wrapper around
the [acceptance simulator](../Acceptance/sim). It uses the manager's
`--runtime` directory for both Unix sockets and publishes real shared memory
frame rings for the app displays. It also keeps the display watch open for each
window and accepts density changes, like a current guest. It reports a release
engine with verified boot. No VM boots and the simulator checks no image
signatures. It lists `min-rollback` and checks that the development build passes
its test public key and no rollback floor.

On the first boot the hosted walk opens Get Info for Lime. It checks the
name and size of a game file, cancels removal, then confirms and waits for a
fresh empty list. It opens Language and checks that the simulator accepted
the request for Lime on display 0 while Android System was open. Only a real
guest can display Android's language choices.

The simulated engine also keeps instances as the real one does. [instances.py](instances.py)
has the `disks-<n>` layout, `state`, `adopt`, `update`, `update --revert`, `update-confirm`,
`attempts`, the milestones and exit codes 78 to 82. The driver asks it for the
`state` of each instance and checks the key digest there.

On the GitHub-hosted Mac only, the driver waits for the manager, launchers
and engine to exit. It starts a new manager with its own temporary home
and cache and checks its lock there. On the first **Remove All Emulatte Data**
attempt, [the simulator holds a state reply](removal_walk.py) until the driver
sees a disabled **Please Wait** button. An unreadable reply must replace
progress with the choice to keep the instances. The driver cancels, checks
the original folder and record and confirms removal on a second attempt.
It checks that a new instance, a preferences file, a graphics cache and a
marked runtime folder are gone after quitting from the report. It records
the runner’s preferences file metadata and checksum, then writes a unique
key in the real Emulatte domain with `defaults`. The Swift driver reads the
exact value through Foundation before removal and checks that the key is gone
after quit, after the update walk and at cleanup. The job logs `defaults read`
for diagnosis. Both walks also check for files written back to the temporary home.
On macOS, Foundation can use the runner’s real per-user temporary folder
even when the test sets `TMPDIR`. The test creates a marked runtime folder
there in that case. Run this check only on a disposable GitHub-hosted Mac.
After waiting for the managers and launchers to exit, the job lists any
paths that appear during cleanup. It saves each failed attempt’s file sizes,
owners and modification times in `late-writes.txt`. It retries every 0.2 seconds
for up to five seconds and reports any paths left when cleanup fails.

A second part, [updates.py](updates.py), runs in a home of its own. It builds
signed packages of made-up images with [image-package.py](../../Tools/Release/image-package.py)
and puts them in a folder, which a development build reads in place of a server.
An image set says in `init_boot.img` how it behaves, such as `behaviour=refuse`.

A third part, [launchers.py](launchers.py), has two instances with the same
apps. It checks that Plum has a bundle identifier in each, and that the later
Lime is called "Lime (Android 2)". It opens the launcher of the stopped second
instance while the first is selected, and expects the second to start. Then the
first instance's launcher has to ask before it stops the second. The driver kills
that launcher after **Stop and Open**, and the first instance still has to start.
Lime asked the same question meanwhile. It has to close it and open. A launcher
whose instance folder is gone has to offer to remove itself. The Dock is not
part of this check. A copy of a launcher outside its folder has to say so and
leave the original alone.

When an Accessibility read fails, the driver keeps looking for the requested
control. A partial list can confirm a match. Checks for missing controls or
an exact set of apps require a complete list. On timeout the walk counts
failed reads by command and attribute and includes the role and title when
macOS supplies them.

For `press`, `click` and `open-dialog`, the driver waits for a readable,
enabled button and presses it once. AppKit can act before returning an
error. The walk checks the result, such as a new question or a clean exit,
and reports the original press error if it cannot confirm the change.
An uncertain click on **Tap** must produce a new selection before the walk
sends Command-Delete.

## What a pass means

* The first start omits `--allow-local-network`. The driver turns on local
  network access in Sharing and restarts the same instance. The simulator
  receives the flag on the second start. It does not route network traffic.
* With input enabled, the first boot lists eleven apps. The driver requests
  widths of 1,100 and 720 points. It checks that the library widens, narrows
  and fits the eleven buttons into fewer columns. It reads their positions
  through Accessibility.
  It also declines **Show Android System** with **Not Now** after a failed refresh.
* On the hosted Mac, the [installer walk](installer.py) adds a dummy
  `ffmpeg` executable to two temporary copies of the [control APK](../Fixtures/bundletool-1.18.3/).
  For `lib/x86/ffmpeg`, the installer lists `x86`, explains that Android
  requires `arm64-v8a` and offers no **Install…** button. For
  `lib/arm64-v8a/ffmpeg`, it lists `arm64-v8a` and enables **Install…**.
  The driver removes both copies without sending either to Android.
* The driver then sends two local APKS files to the running
  manager. The installer selects the base and install-time asset pack for
  the first. The driver checks refusal while locked, cancellation in
  Android and an incompatible package. The last refusal must leave out
  Android’s private detail. With Android System already open behind the
  library, the driver checks that the installer brings the same window
  forward and leaves it open after cancellation. On retry the driver waits
  for Android System to come to the front,
  closes it and reopens the pending question from the Installer. It confirms
  in the simulator and waits for **Installed**. The simulator then replaces
  the app with a newer version. The app has no launcher, so a refresh must
  check the version in Android before removing **Installed**. The installer
  explains why the on-demand pack blocks the second file.
* On the hosted Mac, [the Sharing walk](file_transfer_walk.py) sends a
  picture and a text file through the open panel. A [hosted test patch](panel-folder.patch)
  sets each panel's starting directory to a fresh test folder and checks
  the URL AppKit returns. The driver checks the location menu and the
  contents of the one-file folder. It searches the focused panel for
  the file, since another column can have keyboard focus. It selects the
  matching row through Accessibility. If no row is writable, the driver
  can select a unique icon with AXSelected or AXPick. Otherwise it
  requests list view once with Command-2.
  If the panel stays in column view, the driver can focus the file list
  once. It uses **Edit > Select All** only after verifying keyboard focus
  on the list and checking that the file is its only child. It never
  repeats a selection. It checks the exact URL AppKit
  reports before pressing **Send**.
  The simulator returns its own names and checksums.
  Only the picture carries its original date, in whole milliseconds.
  The walk compares the received file’s bytes and SHA-256 with the original.
  It lists the runner’s Desktop, Documents and Downloads before the transfers,
  after each receive and on exit. Any new entry fails the walk.
  The driver saves a note from Android, cancels a partial transfer and
  checks that an oversized offer leaves no file. It checks the contents
  and date of an existing file both before saving and when another file
  appears after the panel closes. If AppKit asks to replace a file, the
  driver cancels that question. It stops Android during a second partial
  transfer, checks that the temporary file is gone and verifies that
  restarting clears the warning and enables the next transfer.
* The driver selects Start Android in the manager's status menu. The guest
  answers the app list request before the manager publishes its session.
  The driver builds launchers for the returned activities and passes the
  session ID to both with `--session`.
* On the hosted Mac, [a test patch](launcher-drops.patch) makes the manager
  drop Lime's first request for a link. For Plum it closes an established
  link when Plum claims its display. The manager records the requesting PID
  each time. Both launchers must recover in the same process and show a picture.
  Later the manager drops both of Lime's requests. Lime must show an error
  and quit. Opening it again must work in the same Android session.
* The launchers have separate PIDs, expected bundle IDs and distinct display
  ports. Core Graphics initially reports one normal window per launcher.
  Each title matches its app label. The frame width matches the guest width
  in backing pixels. The height allows 20 to 40 points for the title bar.
* The library has **Edit > Find…** and **File > Open**. Its Android menu
  includes **Show Android System**, **Force Stop Android…**, **Keep Android Ready**
  and **Open at Login**. Neither launcher has **Edit > Find…**.
* Each launcher has **Android > Back** and **View > Show Frame Rates**.
  The simulator sends unredacted panel frames. The File menu omits
  Save Screenshot, Copy Screenshot, Start Recording and the old explanation.
* Each launcher's Game menu has Edit Game Controls…, Place Game Controls…,
  Enable Game Controls and Shake. The simulator does not list `motion`, and no `motion` command reaches it.
  With input enabled, only the first Plum launch has a test profile. The
  driver removes it on close. Neither launcher creates a profile, and the run
  ends without a `Controls` folder in Application Support.
* Making Plum 96 points wider and 80 points shorter sends exactly one new
  display mode. Its size change matches the window at the screen scale.
  The input walk holds Shift across a new frame ring on the same Android
  display, releases it and types S without clicking again. The Mac expects
  a normal mode change to keep the display ID. The [guest composer](../../Android/Image/README.md)
  resizes an attached display in place, but this walk cannot prove that a
  particular Android build keeps the ID. If Android replaces it, the Mac
  releases held keys and drops typing focus to protect the new target.
  The simulator then replaces the display with a new ID and no app.
  On the hosted Mac, the driver selects File > Reopen App in the running
  launcher. The simulator records the requested package, activity and new
  display ID before refusing the first request. The driver checks the
  whole alert for instructions to retry and refresh Applications. It dismisses the
  alert and selects Reopen App again. Plum launches once on the new ID and
  port. It keeps its display lease, PID, single window and resized dimensions.
  After Plum quits, opening it again restores the window size and Android
  display dimensions.
  The simulator holds the pause request until the driver chooses Resume
  Android. The manager sends one resume when the pause finishes.
* On the hosted Mac, **Window > Always on Top** changes Plum's Accessibility
  checkmark and its Core Graphics level. Lime stays at its normal level.
  Plum still floats after minimising and restoring, hiding and unhiding, and
  launching a new process. The command is disabled in full screen. On return
  to the desktop Plum floats until the test switches the command off.
  Android System has no such command.
* **Window > Rotate** swaps Plum's content dimensions. The hosted driver
  checks the engine command, the window frame and the saved placement.
  Rotate is disabled while the simulator holds the old picture and in full
  screen. The driver locks the aspect ratio, turns back and checks the
  saved lock. When the simulator reports a quarter turn for a portrait-only
  app, the launcher sends exactly one corrective resize.
* **View > Size** opens in full screen with every choice dimmed. Back on the
  desktop, the hosted Mac chooses **Small Phone**. Plum's content must reach
  360 × 640 points and its latest display mode must match at the screen scale.
  Small Phone is checked. Tablet is too large for the hosted screen and Small
  Tablet dims only while the phone aspect ratio is locked. Android System has
  no **Size** submenu.
* The simulator's `features` answer has no `surfaces` word for the first two
  windows, and neither sends a `surface-` command. Before Lime reopens, the
  driver makes the simulator list `surfaces` and `surface-subscriptions`, which
  a window needs both of. That window sends one
  `surface-enable` with its own display and the session ID. The simulator
  never offers a pool, so its frames still come through the ring. The
  Android System window later asks the same way for display 0.
* VoiceOver and Switch Control are off on the runner. During the window walk,
  the guest gets no `a11y.` request from the manager or from any window.
* The frame rate readout is off, and no window sends `stats` to the engine.
* Closing Plum leaves Lime running. The manager pauses Android after both
  display ports disconnect and keeps the session. Reopening Lime resumes
  that session. Quitting the manager shuts down the guest and removes the
  session file.
* The driver checks the status menu for **Settings…**, **About Emulatte**,
  **Open at Login** and a tick beside **Keep Android Ready**. With the
  library open, Android stays awake for 13 seconds after the last app closes.
  The grace period is ten seconds.
  Closing the library then pauses it.
* Of two copies started at the same moment, one stays and the other quits.
* A second copy started while the first manages Android quits at once. The first
  opens its library, unless a launcher asked for the copy. The session stays.
* The manager is a regular app with a Dock icon while Android System is open,
  alone or after the library has closed. With both windows closed it keeps
  the icon only while an app installation can still ask for confirmation.
* A second window opens about 28 points down and to the right of the first. After
  both have moved and closed, each opens again where it was.
  Each launcher saves its position in a file as well as in preferences.
  Reopening it straight away should restore the last position.
* A window fully covered by Android System stops its frame stream and keeps its
  picture and its text. Uncovered, it subscribes again.
* Close the game controls editor over Plum and resize Plum. In each case the
  simulator holds the next picture until “Waiting for Android…” appears. A
  click during the first hold must show “Click again when the window is ready.”
  It must never reach Android. Hold Shift across the
  second hold, release it and type S without clicking again. Check the engine
  receives the keys in order. Only the key window announces a wait. A click
  on a picture that has lost its input coordinates shows the message immediately.
  Otherwise gaps under 500 ms stay silent and show no message. The message
  clears after presentation. The hosted log prints input gaps in milliseconds
  for editor, uncover, Space and resize events. The two holds include test time.

  When Applications closed over Plum in one hosted Mac run, Plum took about
  two seconds (2,085.9 ms) to regain input coordinates and
  showed the message once. On a physical Mac, the first clicks reached Android
  59 to 83 ms after closing the covering window. The driver checks that Plum
  can accept input before it clicks.

  For a real Mac measurement, repeat each action without a hold and filter
  Console for the InputWait category. Each interval runs from a visible window
  losing its input size to its first usable frame. Time away from the Space
  or behind a covering window is excluded.
* While the simulator takes frame streams and drops them, both windows say so.
  Once it stops, the message goes away by itself.
* Each launcher exits within 5 seconds of its last window closing, or of a quit
  as from the Dock. Quitting the manager with both windows open takes both along
  within 5 seconds, and a third launcher that is showing an error.
  A launcher that stays is sampled, and the sample is in the artifact.
  The driver captures only the named simulator windows, even on timeout.
* **A first install.** Download Android makes a folder with `Instance.json` and
  no disks. Turning on **Keep Android Ready** at this point leaves Android
  stopped. **Start Android** uses the approved download without asking again.
  The default is 64 GB in Android. These simulated images have no
  system size in their metadata, so the app allows 2,000,000,000 bytes for
  it and 1,000,000,000 bytes for updates. The app asks for a 56 GiB data
  disk. The test checks the file size and one line in `engine.log` before
  and after the update. The engine's label and
  the app's record both name release 1. The app keeps no copy of the images
  in the instance.
* **Storage for a saved Android.** The hosted Mac checks the suggested 64 GB
  and the free space after downloading Android. It checks a saved 128 GB
  choice and the free space when returning to setup. The simulated engine
  gives an unreadable answer after the first shutdown, while stopping
  an update that’s waiting for unlock, and when opening a saved instance.
  Each time the library shows **Unavailable**. After
  **Check Again** it shows the data disk’s capacity. Neither state offers
  the storage menu.
* **A replacement during setup.** With the download still present and the
  disks missing, the hosted Mac opens Plum. While the confirmation is open,
  the walk restores another folder with the same UUID. Accepting must leave
  that folder’s record unchanged, with no disks, engine log or session.
  Restoring the original folder and accepting a new question opens Plum.
* **An update that is confirmed.** Check for Updates and Install Update download
  release 2, run `update` and start Android. The guest answers `image.info` with
  the new fingerprint, the app sends one `update-confirm`, and the old folder goes.
* **An update refused at its first start.** Release 3 ends its first start with
  exit 78. With `started=no`, the app runs `update --revert --if-unstarted N`
  for the current disks without asking. The engine checks again under its lock. The app starts release 2
  again, records that it went back by itself and says so in the library.
* **An update sent back by hand.** Release 4 boots to its lock screen, so its
  service never answers and the state stays `pending` with one attempt. The
  library asks for the unlock. The menu bar menu and the library both offer
  Go Back to the Previous Android Version…. Choosing it and confirming stops
  Android, goes back and starts release 2 again. The offer is then gone.
* **Selecting an instance.** Setup makes a second Android with release 5.
  The picker is disabled while Android runs. After stopping, the driver picks
  the original UUID through Accessibility, starts release 2 and checks a note
  on its data disk. No third instance appears.
* **Missing disks.** On the hosted Mac the driver moves the second instance’s
  disks and manifest aside and keeps its download. **Start Android** must ask
  about a new 64 GB instance, even in the session that made the first disk.
  The driver cancels, adds a waiting release to the record and relaunches
  with 128 GB selected. **Keep Android Ready** leaves Android stopped without
  asking or preparing a disk. **Start Android** must ask about 128 GB.
  Cancelling either question leaves the record and engine log untouched.
  Opening Plum asks about an empty disk and shows the saved 128 GB choice.
  Cancel closes Plum. The record must stay unchanged through the next
  disk check. Accepting on the next attempt opens Plum on the second
  instance with a 116 GiB data disk and the window title from its launcher.
* **An interrupted update.** Another manager holds the session lock and installs
  release 5 on the first instance. Its waiting note and local package record are
  missing. A failed start refreshes the state, and the signed manifest restores
  the note. The simulator initially refuses to save confirmation, leaving both
  disk sets in place. On retry it publishes the manifest, fails to sync
  the folder and closes the connection before replying. The manager checks
  the saved state, reports success and removes Go Back from the library
  and menu. It can still send the resume command before shutdown. A refused
  update leaves the old disks and unfinished files alone. Installing
  release 6 clears them.
* **A delayed confirmation.** Release 6 stays pending when Android never
  reports reaching its data disk. After shutdown, another engine holds the
  instance lock. Go Back disappears until the engine releases the lock.
  On the next start the driver replaces the previous release's disk folder
  during confirmation. Emulatte stops Android. Starting again asks whether
  this is a copy or the original. Cancel leaves the manifest and device
  identity unchanged. Open as Original keeps the identity and starts
  release 6. Confirmation succeeds on the third attempt, once the engine
  reports both startup and access to the data disk.
* **Quitting during an instance check.** With Android stopped, the
  [driver](quit_walk.py) holds the first state check open and requests
  Quit. Each helper must receive the cancellation signal and exit before
  the manager closes. A timeout kills the helper without a receipt and
  fails the test. The instance record must stay unchanged.
* **An interrupted disk copy.** The driver interrupts an update before the
  simulator writes its ticket and puts a different ticket in the hidden
  folder. While another engine holds the instance, the library disables
  renaming and removal, including removal from the instance list. After
  the engine releases the lock, the library names the hidden folder and
  leaves its ticket alone. The driver moves the folder aside and checks
  that Check Again clears the warning.
* **Withdrawing permission while Android is stopped.** After the update checks,
  the driver gives a temporary copy of the development app a unique bundle
  ID and signs the copy ad hoc. It uses macOS `defaults` to save the runtime
  configuration and sharing choices in that copy's domain. Only the first
  instance offers Stop Sharing Android Text and Controls. The driver switches
  to the second and back, presses the button, then repeats the switch. The
  button stays hidden. If macOS reports an invalid button during the press,
  the driver still checks for `denied` on the first instance, `revoked` on
  the second and no change on the attached guest. It never presses twice.
  Both stopped instances have the same guest UUID. No guest starts during
  withdrawal.
* **Sharing disabled in Android.** The driver reopens the same copy and
  connects to a separate simulated guest through Android Runtime. The first
  status check fails. Settings keeps the approval and shows it after a retry.
  On the next launch Android reports a withdrawal with the same revision.
  Android Runtime and Sharing show the withdrawal. Settings records
  `revoked` and shows no sharing buttons or
  permission sheet. The manager publishes no grant. The only accessibility
  operation the guest sees is `a11y.status`. The driver checks that both
  local decisions survived. This walk
  leaves VoiceOver and Switch Control off. A build that always treated both as
  off would also pass. Check detection and the permission prompt on a Mac
  with VoiceOver on.
* **Managing instances.** The running Android has a disabled Remove Instance
  button. With Android stopped, the driver renames an instance and checks the
  rest of its record. It cancels removal, then confirms it. The other instance
  stays selected with its own consent. The first instance’s decision stays
  until the driver removes its last dated copy. Removing the last live
  instance returns to setup.
* **Set Aside and Start Fresh.** On the hosted Mac, [set_aside.py](set_aside.py)
  downloads the local test images in that same disposable manager. It starts
  and stops Android, marks the data disk and breaks `instance.manifest`.
  The question names the saved 128 GB choice. Cancel keeps the selected
  instance, folder listing and marker intact. If the folder is replaced
  while the question is open, the app leaves both folders alone. After the
  driver puts the original back, confirming starts a different instance
  with a 116 GiB data disk and zeroes where the marker was.
  After shutdown, the dated folder still holds the original files and marker.
  The driver removes the temporary preferences domain when the manager quits.
* The manager, launchers and simulator exit normally. The driver checks the
  system and user log folders for new player, engine, Python and WindowServer
  crash reports.

## Real input on the hosted Mac

The workflow passes `--input`. This **moves the real pointer**, clicks, drags,
scrolls and types through the HID event tap. Without that flag the test posts
no input. The driver refuses HID actions outside a GitHub-hosted runner.
It checks Core Graphics posting access without prompting. The hosted image
allows it with the access already available to the window driver.

The simulator keeps Plum's original picture while the window changes shape.
The driver uses the window position, title bar, screen scale and side margins
to predict the touch coordinates. It reads all keys, touches and text frames
from one trace, including input on the wrong display.

* The driver waits for Plum's **Enable Game Controls** to be enabled and checked.
  After Plum becomes key, a scroll, a bound A and an unbound S send nothing.
  The click prompt appears. The first input is the click itself.
* The click, drag and lift match the expected positions on Plum. A wheel
  notch moves a finger vertically and lifts it.
* S, Shift D and F reach the keyboard in order. The driver holds A and K
  for two game touches, and S and D for two Android keys. Switching to Lime
  releases both touches on Plum and both keys before the driver sends any
  key up. If one finger lifts first, the other stays in place until it lifts.
  Plum needs a new click.
* **Game > Place Game Controls…** puts Plum's controls over its picture.
  Back and both clipboard commands are dimmed. Clicks, scrolling, a mapped
  key and an unbound key stay on the Mac. Tab and Right Arrow move a handle.
  Cmd-Delete removes a control. Cmd-Z undoes each edit. Escape ends placement
  and Plum needs another click before it accepts typing.
  With mapping off, the driver checks the handle's position on the resized
  picture, drags it and saves with Cmd-S. It undoes the move, saves again
  and clicks Done. Mapping stays off. Recording a macro disables both
  Place in Game… in the editor and Place Game Controls… in the Game menu.
* In Plum the driver records a tap with slight drift and a drag. Stop returns
  to the editor. Before saving, it sets Trio to three runs, Loop to nine and
  Pace to 4×. It checks the saved steps, coordinates and settings, plays
  the recording with R, then reopens the editor and reads the settings back.
* The 1 key sends exactly three Trio taps. The 2 key starts Loop. Once the
  second contact arrives, the key above Tab stops playback. The badge goes
  away and the touch count stays fixed while the engine answers S. The
  driver checks that mapping is off and waits for keyboard focus to return
  to Plum. It restores mapping and presses 3. Pace has two taps with a six-second
  wait. The driver checks the Game menu again after both taps so the menu
  can't take the key press. The simulated engine timestamps each touch on receipt. A delayed
  first tap shortens the measured gap and a delayed second tap lengthens it.
  The walk requires a gap over 0.25 seconds and under 4 seconds. This checks
  for faster than normal playback. Both 2× (about 3 seconds) and 4× (about
  1.5 seconds) pass. The saved file and reopened editor confirm the 4×
  selection. Unit tests check exact speed factors with a controlled clock.
* The walk covers typing a repeat count, choosing 4×, saving and reloading,
  counting the exact runs and stopping with the key above Tab. On a Mac,
  check how 0.5× and 2× feel, try the repeat stepper, and check how the
  badge looks and reads with VoiceOver. Also try stopping by switching
  windows or opening a menu, and check how real games respond.
* A now taps the profile target. With an editor open, the same key types.
  The simulator identifies the live text connection and display for each editor change.
  The driver puts a `q` in the event for A. The password editor enables secure
  event input and types the layout's `a`. The ordinary editor ends secure
  input and gets `q` through the Mac text system.
* Text reaches the guest before each arrow key reaches the engine. The Mac
  asks whether input has settled after each press and release, naming the
  key in each question. It asks again after the drag.
* With the editor still open, switching windows and clicking a side margin
  leaves typing disabled. A click in the picture activates Plum and reaches
  Android. Only the letter typed after that click reaches the editor.
* The driver logs AppKit's Keyboard navigation setting without changing it.
  It reads back the caret and selection in the control label **Tap**.
  Command-Delete leaves **p** with the caret after **Ta** and **Tp** with
  **a** selected. Command-Z restores **Tap** each time.
* Shift-Tab and Tab reach **Starting Layout…** from the label field. Space
  opens the chooser. Return and Escape each cancel a replacement. Down
  selects **Direction Pad and Two Buttons**. **Replace Controls** puts six
  targets on the canvas and removes Tap and all seven macro handles. The
  saved file stays unchanged. Focus returns to **Starting Layout…** after
  each dismissal. One Command-Z restores Tap and all four macros.
* Before undoing the layout, the driver selects **Button 1** and chooses
  **Game > Align Controls > Match Row With > Button 2**. It reads both marker
  centers before and after the command. Only Button 1’s row may change,
  and it must match Button 2’s. Command-Z restores both positions.
* On the second boot, Apple and Berry are in Games. Lime and Plum are in
  Other. The driver checks every app name after excluding known controls.
  It logs the static text, groups and headings on the Applications page once
  and saves them in `library-elements.json`. The heading data is diagnostic.
  Up and Down cross the heading. The driver checks each focus change
  before sending another Tab. Return opens Plum at the end of the second row.
* In **Search apps**, the arrow keys leave Plum selected. Typing **lu**
  leaves only Plum visible. Return leaves the library in front, and clearing
  the search restores all four tiles. Choosing **File > Open** activates Plum.
* The driver chooses **Uninstall…** and **Force Stop…** from File. With
  Keyboard navigation on, it checks that Cancel has focus and Space dismisses
  the sheet. If the sheet itself has focus, the driver also sends Escape.
  Both sheets must close and return focus to the library. The simulator records
  any attempt to stop or uninstall the app, even if Android would refuse it.

Accessibility lists the commands in a closed main menu. To check a command's
state or choose it, the driver waits for any keyboard shortcut highlight
to clear, opens the menu and checks that AppKit selected it. After a choice
or cancellation it waits for the selection to clear and the menu windows
to disappear.

The driver retries a missing menu read up to five times, 0.1 seconds apart.
It never repeats a command press. During placement and recording, the first
readable state decides whether a command is disabled. Checks for a transition,
such as Undo becoming available after an edit, still wait for the change.

One driver posts the keys, mouse events and scrolls through the same HID
source across focus changes. It acknowledges each pointer command after
posting it. The trace must show the middle of the drag before the driver
releases the button. If the trace times out, the log shows the frontmost
app, pointer position and session's left button state before cleanup.

Each check waits up to 30 seconds, polling every 0.1 seconds for the pointer,
focus, prompt, secure input state or trace entries. Each driver call and simulator
socket operation has a 30-second timeout. The driver has 30 seconds to exit
after the last event. No input check sleeps for an assumed delivery time.

This checks delivery to the simulated engine and guest. In a separate
[run on 26 December 2026](../../Docs/FirstRun.md#results-from-26-december-2026)
with a development image, touches reached both app windows. The notes app
also received typed text and scroll wheel input. The full set of focus,
gesture and editing checks still needs a booted guest. A real input method
and a person must check composition, candidate selection and how typing feels.
The password test checks the result and secure input state. It cannot observe
what another input method saw.

## Reading a run

Check the **Exercise app windows** step for `UI smoke passed`. A failed step
fails the workflow.

The separate [Swift alert tests](../PlayerAlertTests/AlertButtonsTests.swift)
check Return, Escape and initial focus for setup, removal, shutdown and rollback.
Return never chooses the destructive button.

The update walk keeps its own files in the artifact: `updates.jsonl`,
`updates-player.log`, `updates-engine.log` and `updates-instance.log`, which is
the last `Instance.json`. The hosted recovery walk records both simulated
boots in `set-aside.jsonl`. The launcher walk keeps `launchers.jsonl` and
`launchers-player.log`.

Download the `ui-smoke` artifact for the simulator trace, player log and,
when capture works, images of Lime and Plum and the resized Plum window.
Only the synthetic IOSurface step requires a window capture on the hosted Mac.
The helper can read a redacted window title through Accessibility.
The menu actions, window
placement, menu titles, resize and close buttons require Accessibility. The hosted runner
already grants it.

The player counts a picture as shown after 30 drawables without a time.
The hosted test covers this path. It cannot measure Metal's first presentation time.

The test sets the window size once. It cannot prove drag coalescing, pixel
correctness, Android boot or guest app behaviour. In the separate run with
Android, dragging a window corner changed the layout without black bars.
Rotating the window twice restored its size. Both windows returned to their
original positions and sizes after relaunch.

The update walk proves the app's half against a simulated engine. It cannot prove that a real engine
clones disks, verifies images or keeps a way back. It bypasses the library
grid. The windows, display leases, runtime
manager and shutdown path all come from the built app.

## Check removal in the Mac app

Use a disposable Mac account with only test data. If you want anything back,
copy `~/Library/Application Support/Emulatte` elsewhere before starting.
The final run moves game control layouts and even old-layout instance
folders to the Trash and deletes downloaded Android
images for good. Every copy of Emulatte with the same bundle identifier in
that account loses settings, launchers and Open at Login. Keep the Trash
intact until you have compared the results.

Run the built Emulatte.app. A test process has a different preferences domain.
Turn on Open at Login so you can check that removal turns it off.

1. Start Android and save a small file from Android. In the save panel press
   Command-Shift-G to reach the hidden Library folder. Enter
   `~/Library/Caches/org.local.emulatte` and save as `from-android.txt`.
   Save a diagnostics zip beside it as `report.zip`. Open **Emulatte > Remove All Emulatte Data…**
   and press Escape. Android should still run. In Terminal, check the exact
   marks written by the app. Both commands in the loop should print `1`.

   ```sh
   for name in from-android.txt report.zip; do
     key=$(printf %s "$HOME/Library/Caches/org.local.emulatte/$name" |
       tr '[:upper:]' '[:lower:]' | openssl dgst -sha256 -binary | base64)
     defaults read org.local.emulatte "saved.$key"
   done
   ```

2. Save a game control layout. Move a window and change an app setting so
   you can recognise them later. Stop Android, open the removal sheet and
   compare the listed sizes with Android Runtime. Press Return. The sheet
   should cancel and the layout should still open.
3. Open the sheet again. In Finder, add a file inside the app's
   `Application Support/Emulatte/Controls` folder named `com.example.check.json`.
   Confirm removal. Expect a second question with the updated list before
   anything moves. Cancel and verify both layouts are still there.
4. Reopen the sheet and clear **Android instances**. Leave the sheet open for
   one minute without changing anything. Confirm once. Expect the report
   without another question. If the sheet asks again, record the exact path
   under **Changed item** before responding. If no path appears, record the
   full question. Note whether each repeat names the same file, a new database
   journal or a window state file. Compare the Trash with the sheet. Launchers,
   layouts, drafts and `com.example.check.json` should be there. Instances,
   downloaded images and the two marked files should remain in place.
   Check the report for the protected cache. While the report is open,
   run `open -n /Applications/Emulatte.app` with the path to your build,
   or open a copy from another folder. A normal launch just brings the
   running copy forward. The second copy must not start Android or take
   over the library. Quit from the report. In **System Settings > General > Login
   Items & Extensions**, check that Emulatte is no longer set to open at login.
5. Before reopening, inspect `defaults read org.local.emulatte` and
   `~/Library/Saved Application State/org.local.emulatte.savedState`.
   Expect the save marks and the remaining instances’ accessibility choices
   to remain. Record any other old preferences or window
   state that came back. Run the loop again. Reopen, select the instance in
   **Android Runtime** and choose any custom engine, images or key again.
   Start it and check that its apps and camera and network choices remain.
6. Stop Android and repeat with **Android instances** selected. Try a current
   instance with a waiting update. Expect a choice to keep all instances or
   cancel before anything moves. Cancel and finish or revert the update.
   For a dated folder with a waiting update, expect a question naming the folder
   and both versions. Cancel once and check the folder still exists. Repeat
   and confirm. Any Finder copies should stay and appear in the report. Check the
   Trash for each instance, including dated folders. Open each readable
   `Instance.json` there and check that `settings` is empty. Downloaded images
   are permanently deleted. Quit and verify that both saved files and their
   marks survived this second removal.
7. Delete just the test files you saved in step 1. Run removal again. The
   old marks should no longer keep that cache folder in place. After quitting,
   neither key from step 1 should be present.
