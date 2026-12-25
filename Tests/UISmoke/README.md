# macOS window smoke test

[UI smoke](../../.github/workflows/ui-smoke.yml) runs on GitHub's hosted
`xcode-27` image for pushes to `main` and `work/**`, and for pull requests.
Use a disposable runner with a logged-in desktop. The test opens real windows
and uses the session's Launch Services and distributed notifications.

## What runs

The workflow builds the release app with [Tools/build-macos.sh](../../Tools/build-macos.sh).
The Swift helper compiles the same launcher sources with the package's debug
notice lookup so it can sign bundles from the checkout. Python starts the
manager and Lime directly to control their environment and collect their exit
status. The driver opens Plum through Launch Services, as the library does.

The manager and launchers share a temporary `HOME` and `CFFIXED_USER_HOME`.
The driver supplies a managed configuration through the argument domain of
`UserDefaults`. It creates nine tiny image files for the normal snapshot import.
The manager starts [avo-vmm](avo-vmm), an executable Python wrapper around
the [acceptance simulator](../Acceptance/sim). It uses the manager's
`--runtime` directory for both Unix sockets and publishes real shared memory
frame rings for the app displays. It also keeps the display watch open for each
window and accepts density changes, like a current guest. It reports a release
engine with verified boot and checks that `--avb-key` supplies the test bytes.
The driver checks the public key digest in the instance's boot record. No VM
boots and the simulator checks no image signatures. It lists
`min-rollback`, knows `--avb-min-rollback` and fails if this development build
passes it.

## What a pass means

* The driver selects Start Android in the manager's status menu. The guest
  answers the app list request before the manager publishes its session.
  The driver builds launchers for the returned activities and passes the
  session ID to both with `--session`.
* The launchers have separate PIDs, expected bundle IDs and distinct display
  ports. Core Graphics reports one on-screen layer-zero window per launcher.
  Each title matches its app label. The frame width matches the guest width
  in backing pixels. The height allows 20 to 40 points for the title bar.
* Each launcher's File menu disables Save Screenshot, Copy Screenshot and Start
  Recording and explains why. The simulator sends unredacted panel frames.
* Each launcher's Game menu has Edit Game Controls…, Enable Game Controls and
  Shake. The simulator does not list `motion`, and no `motion` command reaches it.
  With input enabled, only the first Plum launch has a test profile. The
  driver removes it on close. Neither launcher creates a profile, and the run
  ends without a `Controls` folder in Application Support.
* Making Plum 96 points wider and 80 points shorter sends exactly one new
  display mode. Its size change matches the window at the screen scale.
  The manager's Pause Android and Resume Android actions reach the simulator.
* The simulator's `features` answer has no `surfaces` word for the first two
  windows, and neither sends a `surface-` command. Before Lime reopens, the
  driver makes the simulator list `surfaces` and `surface-subscriptions`, which
  a window needs both of. That window sends one
  `surface-enable` with its own display and the session ID. The simulator
  never offers a pool, so its frames still come through the ring. The
  Android System window later asks the same way for display 0.
* VoiceOver and Switch Control are off on the runner, and the guest gets no
  `a11y.` request from the manager or from any window.
* The frame rate readout is off, and no window sends `stats` to the engine.
* Closing Plum leaves Lime running. The manager pauses Android after both
  display ports disconnect and keeps the session. Reopening Lime resumes
  that session. Quitting the manager shuts down the guest and removes the
  session file.
* With Keep Android ready on and the library open, Android stays awake for
  13 seconds after the last app closes. The grace period is ten seconds.
  Closing the library then pauses it.
* A second copy started while the first manages Android quits at once. The first
  opens its library, unless a launcher asked for the copy. The session stays.
* The manager is a regular app with a Dock icon while Android System is open,
  alone or after the library has closed. With both closed it is not.
* A second window opens about 28 points down and to the right of the first. After
  both have moved and closed, each opens again where it was.
* A window fully covered by Android System stops its frame stream and keeps its
  picture and its text. Uncovered, it subscribes again.
* While the simulator takes frame streams and drops them, both windows say so.
  Once it stops, the message goes away by itself.
* Each launcher exits within 5 seconds of its last window closing, or of a quit
  as from the Dock. Quitting the manager with both windows open takes both along
  within 5 seconds, and a third launcher that is showing an error.
  A launcher that stays is sampled, and the sample is in the artifact.
* The manager, launchers and simulator exit normally. The driver checks for
  new player and Python crash reports in the system and user log folders.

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

* After Plum becomes key, a scroll, a bound A and an unbound S send nothing.
  The click prompt appears. The first input is the click itself.
* The click, drag and lift match the expected positions on Plum. A wheel
  notch moves a finger vertically and lifts it.
* S, Shift D and F reach the keyboard in order. Switching to Lime releases
  two held keys before the driver sends either key up. Plum needs a new click.
* A now taps the profile target. With an editor open, the same key types.
  The driver puts a `q` in the event for A. The password editor enables secure
  event input and types the layout's `a`. The ordinary editor ends secure
  input and gets `q` through the Mac text system.
* Text reaches the guest before each arrow key reaches the engine. The Mac
  asks whether input has settled after each press and release, naming the
  key in each question. It asks again after the drag.

Each check waits up to 30 seconds, polling every 0.1 seconds for the pointer,
focus, prompt, secure input state or trace entries. Each driver call and simulator
socket operation has a 30-second timeout. One driver keeps the keyboard
source open across focus changes. It has 30 seconds to exit after the last
event. No input check sleeps
for an assumed delivery time.

This checks delivery to the simulated engine and guest. A booted Android
device must confirm focus, gestures and edits in an app. A real input method
and a person must check composition, candidate selection and how typing feels.
The password test checks the result and secure input state. It cannot observe
what another input method saw.

## Reading a run

Check the **Exercise app windows** step for `UI smoke passed`. A failed step
fails the workflow.

Download the `ui-smoke` artifact for the simulator trace, player log and,
when capture works, images of Lime and Plum and the resized Plum window.
Missing screen recording permission does not fail the test. The helper can
read a redacted window title through Accessibility. The menu actions, window
placement, menu titles, resize and close buttons require Accessibility. The hosted runner
already grants it.

The hosted Mac's display never reports when Metal showed a drawable. The player
takes a picture as shown after 30 drawables without a time, so a pass covers
that path and not Metal's own first presentation time.

The test sets the window size once. It cannot prove drag coalescing, pixel
correctness, Android boot or guest app behaviour. It bypasses the library
grid. The windows, display leases, runtime
manager and shutdown path all come from the built app.
