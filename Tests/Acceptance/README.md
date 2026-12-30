# Emulatte acceptance checks

Run these checks from the repository root with Python 3.9 or later. They use
the standard library. Neither runner boots Android.

## Development lab

For a reproducible session, use the [prebuilt test fixtures](../Lab/README.md).
The `cases` command creates its own panel, drives the seven cases below and
removes the panel. It runs headlessly with no Mac windows, assistive features,
screen capture or desktop input. Preview it with
`python3 -B Tests/Acceptance/lab.py cases --dry-run`. The individual commands
below describe separate, manual exercises and also work with other apps.

Use a disposable, unlocked `userdebug` or `eng` image with `avo-vmm-dev`.
`lab.py` refuses the release engine even through the test starter.
Only manual exercises with prompts need Android System open.
Close other display managers and accessibility sessions and disable automatic
pause. Use a test account with
synthetic text. Set `RUNTIME` to the private socket directory of the running
engine and `SERIAL` to that same guest's adb serial. Every live command checks
the engine's features and Android's build type before acting. With `--adb` it
also checks debuggability and compares build type and fingerprint. Two VMs
from the same build can match, so check the serial yourself.

Use a free app port from 1 to 15. The example adds a 720 by 1280 panel at
60 Hz without creating a Mac window. Keep the logical Android ID returned
by `create` for the other commands. Port and ID are different.

```sh
lab() { python3 -B Tests/Acceptance/lab.py --runtime "$RUNTIME" "$@"; }
lab displays
DISPLAY_ID=$(lab create 1 720 1280 60 | python3 -c 'import json,sys; print(json.load(sys.stdin)["display"]["id"])')
lab displays
lab launch "$DISPLAY_ID" com.android.settings
lab launch "$DISPLAY_ID" com.android.settings com.android.settings.Settings
```

The guest accepts only launcher activities. Omit the activity for packages
with one launcher. Use the package and full launcher class of your test app
for the form checks. Normal RPCs use the device suite's 10 second timeout,
adjustable with `--timeout` before the command. A display stays attached
until you remove it. If creation times out, run `lab displays` to check.

### Use an engine without named sockets

The device suite, focused runner, release marker and compatibility tests
need named sockets. The developer engine creates them itself. The release
engine (`avo-vmm`) takes [connections from the app](../../Tools/Engine/README.md#connections-from-the-app)
that started it. Its runtime folder has no `control.sock` or `vsock.sock`.

For a disposable release test, start `avo-vmm` through
[`engine_starter.py`](engine_starter.py) on each boot. The starter opens
both sockets. Any process running as your Mac user can use them.
Set `IMAGES` to the verified image folder, `KEY` to its trusted
`.avbpubkey` file and `INSTANCE` to the test instance folder. Use a separate
private folder outside the instance for `RUNTIME`. Keep the starter running
in one terminal and use the same `RUNTIME` in the other.

```sh
python3 -B Tests/Acceptance/engine_starter.py -- \
  build/Engine/avo-vmm cuttlefish "$IMAGES" --instance "$INSTANCE" \
  --runtime "$RUNTIME" --avb-key "$KEY" --no-microphone
```

For prompts, connect a development build of Emulatte to `RUNTIME` with
[Running engine](../../Docs/FirstRun.md#running-engine) and open Android
System. Leave the app ports free for the tests. The starter provides no
adb connection. For the optional window checks add `--window 3` before
the `--` in the command above.

| Socket | Connections |
| --- | --- |
| `control.sock` | Control, manager |
| `vsock.sock` | Guest port 5701 |
| `window-3-control.sock` | Control for the window of display 3, with `--window 3` |
| `window-3-vsock.sock` | Guest port 5702 for display 3, with `--window 3` |
| `window-3-end.sock` | None. Connecting ends the lease of display 3, and the reply is the engine's result |

- The sockets appear once the engine can serve them. They go when it ends.
- The engine writes the display's byte to the guest. A client must not send it.
- The number after `CONNECT` has no effect. `footprint_adb.py` needs port 5555,
  so it works only with the developer engine's own socket.
- Ctrl-C or `SIGTERM` closes the channel. The engine then shuts Android down,
  and the starter exits with the engine's status.

The system can report the starter as the process at the other end of a
connection. On macOS the reported process can change after the engine
replies. On Linux the starter remains the peer. The device suite skips
live shutdown checks when it cannot identify the engine. For CPU and
memory measurements you can pass the engine's PID to
`emulatte_acceptance.py --pid`. Check that it belongs to the intended
instance. The runner checks the executable name only.

On a Mac, use a free display to check the frames from a running test
engine. Set `SUPPORT` to the private folder you passed to the engine as
`--support-dir`. In a second terminal, run

```sh
swift run SurfaceProbe real-guest --runtime "$RUNTIME" --support "$SUPPORT" --display 0
```

Display 0 shows Android System. For an app, use its engine port from 1
to 15. The probe checks the engine and its surface features before it
takes the display lock. Without `--runtime`, it looks for a single engine
with a control socket in a private folder. An app-managed release engine
has no such socket.

### Check a release window

Use a disposable Android 17 release that lists `window-port`. Start the
engine through the starter with `--window 3`. This opens the sockets only.
Close other display managers, wait for Android to unlock and leave port 3
free. Run the check in the second terminal.

```sh
python3 -B Tests/Acceptance/release_window.py --disposable-runtime "$RUNTIME" --window 3
```

The check creates a 720 by 1280 panel, exercises two leases on it and
removes it. Expect two `lease-ended` events followed by `complete`.
To repeat the checks by hand, send `display 3 720 1280 60` on the manager's
`control.sock`. Check that `displays` on the manager's `vsock.sock` lists
the new panel. On each guest connection, wait for the reply to
`CONNECT 5701` before sending a request.

1. Send `subscribe 3` on `window-3-control.sock` and keep it open. Closing
   the last control connection also ends the window's guest streams.
2. Send `install` without any package data on `window-3-vsock.sock`. The
   guest answers `unknown operation` on the window service at port 5702.
   Reconnect for `displays` and again for `displays.watch`. Both should
   list just the new panel. Keep the watch open.
3. Connect to `window-3-end.sock`. Expect `accepted` and both streams to
   close. Repeat with a new subscription and watch, closing the end
   socket before reading the reply. The manager should still answer on
   its original connection and list the same displays.
4. Send `display 3 off` on the manager's `control.sock` and check that
   the original display list returns.

### Accessibility stream and field samples

Confirm permission only for this disposable instance. The lab opens the
guest bridge directly, independent of VoiceOver and Switch Control. A watch
can include protected windows. The guest must show an unrevoked revision.
Use a private directory, restrict the files to your
account and delete the captures when done. A snapshot can include a revealed
password the bridge failed to recognise.

```sh
umask 077
LAB_DIR=$(mktemp -d)
lab watch "$DISPLAY_ID" --allow-accessibility --once
lab watch "$DISPLAY_ID" --allow-accessibility --interactive | tee "$LAB_DIR/watch.jsonl"
```

The second command accepts one JSON object per input line until EOF. Use
IDs from that live watch. For example, `{"node":12,"action":"focus"}` focuses
node 12 and `{"node":18,"action":"click"}` clicks node 18. Use the guest's
[action names and arguments](../../Android/GuestService/README.md#accessibility).
The client supplies the current grant and display. Omit `--interactive` to
stream without commands until interrupted. Each snapshot has the host's
Unix receipt timestamp in nanoseconds in `received_ns`. A lock clears the
action targets. A disconnect ends the watch.

#### Case 1. Reveal and hide

Open the synthetic form, then run the command below once each for a native
field, a Compose field and a Chromium field. Repeat with the password already
revealed and focused before opening the watch. Inspect the first snapshot's
`focus` and every node that reports `focused`. The page and its input can both
claim focus.

```sh
lab --adb "$SERIAL" field "$DISPLAY_ID" --allow-accessibility | tee "$LAB_DIR/field.jsonl"
```

Field mode prints ID, role, bounds and flags for the tree. Only an explicit
sample prints the complete selected node. Replace 12, 14 and 18 below with the
password, next field and reveal control in this watch. Wait for the expected
snapshot or visible state after each action. A reveal can leave the wire
snapshot unchanged. If the app recreates the field, use its new ID.

```jsonl
{"node":12,"action":"focus"}
{"node":12,"phase":"hidden-focused"}
{"node":14,"action":"focus"}
{"node":12,"phase":"hidden-unfocused"}
{"node":18,"action":"click"}
{"node":12,"phase":"revealed-unfocused"}
{"node":12,"action":"focus"}
{"node":12,"phase":"revealed-focused"}
{"node":18,"action":"click"}
{"node":12,"phase":"hidden-again"}
```

`same_id` compares with the first sample in this session. `inputType` is the
current **keyboard** editor from `dumpsys input_method`, possibly the next
field, or null when idle. The dump and its history are never saved. Check
the entire sampled node for the synthetic value and compare its masked value
and password flag through reveal, focus loss and hide. End with Ctrl-D.

#### Development trace for timing and mark counts

The stock guest lacks input callback timestamps and a mark counter. For those
two measurements only, use a clean developer checkout with the
[remix build inputs](../../Android/Image/remix/README.md#update-the-guest-service)
in `$work`. Set `PATCHES` to the absolute path of **this** Tests/Acceptance
directory. Use the guest sources and both patches from the same revision.
On Linux, run this in the guest source checkout.

```sh
labgit() { env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git "$@"; }
(
  set -e
  labgit apply "$PATCHES/lab-trace.patch"
  trap 'labgit apply -R "$PATCHES/lab-trace.patch"' EXIT
  labgit apply "$PATCHES/lab-marks.patch"
  trap 'labgit apply -R "$PATCHES/lab-marks.patch" && labgit apply -R "$PATCHES/lab-trace.patch"' EXIT
  Android/Image/remix/guest.sh "$work"
)
```

Copy the APK to the adb host if necessary. Install it only on the matching
disposable development image. After reboot, unlock user 0 and create your
panel again. These commands assume the APK is in `$work` on the adb host.

```sh
adb -s "$SERIAL" install -r --allow-persistent "$work/EmulatteGuestService.apk" && adb -s "$SERIAL" reboot
# After unlocking
previous=$(adb -s "$SERIAL" shell getprop log.tag.EmulatteLab)
adb -s "$SERIAL" shell setprop log.tag.EmulatteLab DEBUG
```

The optional patches log only while an authorised watch is live on the
unlocked display and debug logging is enabled. Each line carries the display,
event kind and numbers such as guest uptime in milliseconds or the count of
additions to the exact password sets. The [lab restart case](../Lab/README.md)
also records its synthetic target’s PID, task, root and view numbers.
At `VERBOSE`, masked nodes in the lab fixture also report a snapshot sequence,
node number, focus flag and fixed names for the mask and editor decisions. The
keyboard reports whether it knew the display for a password editor. No node
text, keystroke, input type or address is logged. Keep a single watch open. Close unrelated editors and
disable other keyboard services. Restart a measurement if logcat rotates,
the guest restarts, focus is ambiguous or logging was off. When done, restore
the tag and discard the instance or reinstall the unmodified guest and reboot.

```sh
adb -s "$SERIAL" shell "setprop log.tag.EmulatteLab '${previous}'"
```

#### Case 2. Focus and keyboard timing

Use a form with two focusable fields and a focusable button. Run field mode
with the trace enabled. Send the first line and wait for 50 `move` rows.
Refocus a field, send the next line and wait for `typing`. Type ten synthetic
characters through the keyboard before sending the last line.

```jsonl
{"measure":"focus","password":12,"next":14,"button":16,"moves":50}
{"measure":"begin"}
{"measure":"end","keys":10}
```

Each move returns to the password first, then alternates between the next
field and the button. Allow at least 50 seconds for the 500 ms settling
interval after each focus plus adb and action time. The signed `start_ms`
and `finish_ms` compare the first input start or restart and finish with
the Android focus event time. A negative value means the callback preceded
the event. Null means no callback was observed during the interval, common
for buttons. `typing-end` reports starts, restarts and restarts per key.
Use the actual number of characters typed.

#### Case 3. Ordinary fields on 50 forms

Use 25 separate sign-in and 25 sign-up forms with synthetic credentials.
Start a fresh field session per form, changing `N` from 1 through 50. Keep all
ordinary fields in the tree until the final sample. No trace is needed.

```sh
N=1
lab --adb "$SERIAL" field "$DISPLAY_ID" --allow-accessibility | tee "$LAB_DIR/form-$N.jsonl"
```

List **all** ordinary field IDs, including the next field. The first line
focuses the password, moves focus and counts ordinary nodes flagged as
passwords one second after observing the move. Wait for the `one-second` row.
Complete the form with synthetic data. Send the last line before navigating
away. End with Ctrl-D. Repeat if an ID disappeared or was reused.

```jsonl
{"measure":"form","password":12,"next":14,"ordinary":[14,15]}
{"measure":"form-end"}
```

```sh
python3 - "$LAB_DIR" <<'PY'
import json, pathlib, sys
totals = {"one-second": [0, 0], "end": [0, 0]}
for n in range(1, 51):
    with (pathlib.Path(sys.argv[1]) / f"form-{n}.jsonl").open() as stream:
        rows = [r for r in map(json.loads, stream) if r["event"] == "form"]
    if [r["phase"] for r in rows] != list(totals):
        sys.exit(f"Repeat form {n}")
    for row in rows:
        total = totals[row["phase"]]
        total[0] += row["masked"]
        total[1] += row["fields"]
for phase, (masked, fields) in totals.items():
    print(phase, masked, "masked out of", fields)
PY
```

#### Case 4. Sharing starts after reveal

Repeat case 1 in Chrome and Compose, first on a still form and then with a
continuous animation. Use a fresh app window for each case. Reveal and focus
the password before starting sharing. Sample immediately and again after
moving to the next field. Check for clear text and for an ordinary field
remaining masked. In Chrome, look for `page-focus` rows. Each measures the
observed interval from a snapshot with a focused web page and no focused
input to a focused field. Check IDs and bounds against the form. This is a
host observation. It misses time before the first snapshot and transitions
coalesced by Android or the guest. A missing row does not mean zero delay.

#### Case 5. Scrolling password lists

With both patches enabled, open a blank screen in a fresh fixture window.
Start field mode and wait for its snapshot. Send the first line for the
baseline. Open a 1,000-entry list of synthetic password fields. Use its
scrollable node instead of 22 below. Repeat the scroll action after each
snapshot until the fixture shows row 1,000. Let the tree settle, then send
the last line. Repeat in a Compose list and a web app, using fresh sessions.

```jsonl
{"measure":"marks"}
{"node":22,"action":"scrollForward"}
{"measure":"marks"}
```

Report `new` from the final row. Recycled views can reuse identities, so
the count need not equal 1,000. This counts exact insertions, excluding
temporary masks, duplicate marks and fields in already collapsed windows.

#### Case 6. Nested content and reconnect

Use a fixture with a SurfaceControlViewHost embedding a second one, with a
synthetic password field and an ordinary sibling in the deepest view. Run
case 1 there. Focus the deepest field, reveal it and leave it revealed.
Close the watch with Ctrl-D and open field mode again in the same guest
process. Identify the field again by bounds. Repeat these lines with the
current IDs before and after reconnect.

```jsonl
{"node":12,"action":"focus"}
{"node":12,"phase":"revealed-focused"}
{"node":14,"action":"focus"}
{"node":12,"phase":"revealed-unfocused"}
```

Verify actions reach the inner view, only the password stays masked and
the outer controls remain usable. IDs are local to a session. Never replay
an ID from the previous watch.

Repeat once with Emulatte as the only accessibility service and once with
another service already enabled. If the reconnect restarts accessibility,
Android can assign new window IDs. Record whether a previously revealed
password becomes visible when neither the app nor the keyboard signals it.

#### Case 7. PIN lock during a snapshot and a shared file write

Use a PIN and grant notification access on the disposable guest. Disconnect
any existing Mac folder and notification mirror. Use a static fixture with a
large accessibility tree on the test panel. On Android System, use a test
app that can post public notifications, open an existing document in `rw`
mode and perform unbuffered reads and writes on a worker thread while locked.
Keep its descriptor open until the check finishes. In the manual mode below the operator
provides the fixture app. The automatic session includes a worker.

```sh
lab lock "$DISPLAY_ID" --bytes 16777216 --allow-accessibility | tee "$LAB_DIR/lock.jsonl"
```

1. At the prompt, post one public notification and press Return. The lab
   attaches a synthetic folder with a zero-filled file. The example gives it
   a logical size of 16 MiB. It neither opens a Mac path nor saves writes.
2. In the Android file picker, open **Mac → lab.bin**. Read from the file,
   then start a large sequential write with multiple chunks. The lab waits
   without a deadline for the first write header. It pauses before draining
   the payload and the first snapshot. Check `write_bytes` and
   `snapshot_bytes` in the `paused` row. Android can split a large write into
   smaller requests. Each folder chunk is at most 1 MiB.
3. Lock Android when prompted. Keep the PIN screen visible and press Return.
   The lab confirms the lock, drains the two frames already in flight and
   acknowledges the first write. It expects a `locked` tree event, withdrawal
   of the test notification and `locked` refusals for a new valid folder
   attachment and an accessibility action.
4. Keep Android locked. Have the worker retry a read at a fresh offset and
   another write on the same descriptor. Expect file errors. Post another
   public test notification. Press Return after both attempts. The lab
   checks for queued bytes and requires 250 ms of silence on each stream.
   A new request, snapshot, announcement or notification fails the check.
5. Unlock, post a fresh public notification and press Return. Check for
   `resumed` with a higher sequence and close the test descriptor. The lab
   disconnects the folder and both watches on exit.

The tool records lengths and sequence numbers only. A frame can already be
in the transport buffers before lock. This case measures what reaches a
paused reader. Establishing whether a guest write actually blocked requires
guest-side I/O tracing. Repeat with a larger tree if the first one was small.

### Log request and retry checks

Keep both machines awake and unlocked. Start each case outside the previous
cooldown. Every successful collection, including the last probe in a check,
starts another 60 second cooldown.

```sh
lab log
# After at least 60 seconds of guest uptime
lab log --check completed
# After at least another 60 seconds of guest uptime
lab log --check interrupted
```

Approve in Android System when asked. For the interrupted case leave its
first prompt alone until the guest times out. On development images the
dialog and guest both allow a minute. If the dialog returns an empty result
first, Android counts that as completed. The 359 second check will then fail.
Repeat with a fresh interruption. A locked device or an existing cooldown
cannot start this test.

The tool drains each chunk, checks the final reply and prints only byte counts.
It requires `log_cooldown` immediately and one second before expiry, then a
complete fresh read one second after expiry. Allow 60 seconds for Android
plus the normal RPC timeout for each read. The one-second margin accommodates
delivery of the final reply. A suspended VM invalidates the timing.

At the end, remove only the panel you created. Both port and ID must match.

```sh
lab remove 1 "$DISPLAY_ID"
```

## Run the device suite

Use a disposable guest with `avo-vmm-dev` or the
[test starter](#use-an-engine-without-named-sockets). Unlock user 0.
Disable automatic pause, close app windows and stop other display managers
and clipboard watches. Close
other accessibility sessions before running these checks. Start with
motion, GPS sharing and the microphone off. The engine cannot report their
previous values. Keep Android System available on display 0. Set `RUNTIME` to
the private folder with `control.sock` and `vsock.sock`.

```sh
python3 -B Tests/Acceptance/device_suite.py --runtime "$RUNTIME"
```

For a development image with adb enabled, add `--adb "$SERIAL"` using the
serial of that same guest.

Budget one to three minutes for the default run on a responsive guest.
An earlier 162-row run took 13 seconds. On 26 December 2026 the suite ran
twice against Android on an M3 Pro with 36 GB of memory and macOS 27.0.1.
The developer engine came from `f4ca07f8`. The runs took 7.9 and 5.7 seconds.
Each produced 175 rows. Of those, 103 passed and 72 were skipped. None
failed. The skips covered interactive checks, optional fixtures and shutdown.

A simulator run takes about 2 to 3 seconds on Linux. Each missing
event can add a full timeout. Human prompts have no deadline.

The default runs safe checks and checks that restore their changes. It sends
invalid requests and tests protected packages, including refusal of removal.
It never approves prompts. It unplugs only the display it added, restores its
density before removal, resumes after pause, turns feeds off, and removes its
own test files. Use a fresh guest because opening activities can affect task
history. The engine cannot restore a previous GPS fix. Keep reports private.

For OBB access, allow the guest service to install unknown apps on an ongoing
basis and restart Android first. A setup refusal skips the affected checks.
For `refused`, allow the service and reboot. For `unavailable`, reboot.
Invalid inputs pass only on the expected name or missing-file error.
Grant notification access to test the listener.
See the [guest instructions](../../Android/GuestService/README.md).

The port subscription opens before launch. It checks the buffered events
after the app has drawn because an idle display may publish no frames.

The suite reads the host items, reply fields and lock codes from the
[guest contract](../../Android/GuestService/protocol.json). Each host item
must appear once across `following` and `held`. The suite tests appearance,
languages, font scale, 24-hour time, Reduce Motion and Increase Contrast.
It skips held items, custom animation or contrast values and new items
without a safe restoration procedure.

On a fresh image an unset night mode means light. An absent locale list
uses `persist.sys.locale`, then `ro.product.locale`. After restoring the live
value the suite removes settings that were absent, restores the saved
locale property and checks the result. A denied restoration fails the row.

### Options

- Omit `--adb` to skip checks that need an outside observer or cleanup.
  With adb the runner reads settings, time, package names, Downloads, resumed
  activities and logcat. It uses adb writes only to restore settings, the
  original persistent locale and this run's Downloads folder contents.
  It sends operations under test through the guest and engine sockets.
- `--port` selects an unused port from 1 to 15. It defaults to 1. The suite
  uses 720 by 1280 and 960 by 720 at 60 Hz. `--package` selects a launcher
  package. The default is Android Settings, or Lime in the simulator.
- `--rotate-package` names an installed launcher locked to portrait. Secondary
  displays ignore the rotation sensor. After resizing to landscape the runner
  closes one watch, launches this app and checks the surviving watch for a
  quarter turn. Rotation leaves panel dimensions unchanged.
- `--receiver` names a disposable installed app that accepts plain text, a
  text file and mixed files. The suite also offers text to the guest service,
  which has no share handler and should return `unsupported`.
- `--interactive` enables microphone capture, notification settings, clipboard
  replacement, a manual time-format change, keyguard checks and file picking.
  Follow the terminal instructions. Keep clipboard sync off. The guest cannot
  restore the original clipboard metadata. Without adb, delete the imported
  files when prompted.
- Add `--apk` and `--install-package` together for a trusted, disposable APK
  absent from the guest. Cancel any unexpected update on first install.
  Android can hide packages. The runner starts a second install of the same
  test app under keyguard. Unlock for that confirmation. It tests force-stop,
  cancellation and confirmed uninstall only on the new package. Check for
  leftover installs and files after a disconnect.
- `--shutdown guest` requests Android shutdown last. `--shutdown locked` also
  needs `--interactive` and asks you to lock first. `--shutdown sigterm` signals
  the control peer. With `--shutdown parent`, exit the engine's parent
  when prompted. Each path needs its own boot. All four require the
  control peer to be named `avo-vmm` or `avo-vmm-dev` on a live run.
  The runner checks socket closure and process exit. It cannot observe exit
  status or prove that the engine reached Android before it exited.
- `--timeout` defaults to 10 seconds per socket, event, observation or adb
  command. It bounds stalls. The suite polls changing state every 0.1 seconds
  and checks for unwanted watch events for 0.25 seconds. The shutdown wait is
  30 seconds, the engine's longest grace period. SIGTERM gives Android 10
  seconds. The clock test sets host time plus 10 seconds so an ignored write
  is visible. It allows 3 seconds for Android's 2-second adjustment threshold
  and whole-second readings. It restores the original offset.
- `--output` takes a new directory. The default is `device-<timestamp>` in the
  current directory. The runner creates it with mode 0700.

For a full interactive run, set the package and file variables first.

```sh
python3 -B Tests/Acceptance/device_suite.py --runtime "$RUNTIME" --adb "$SERIAL" \
  --receiver "$RECEIVER" --rotate-package "$PORTRAIT" --interactive \
  --apk "$APK" --install-package "$TEST_PACKAGE" --shutdown guest
```

### Read device results

The terminal and `results.md` show one row per check. `results.json` has
`schema_version` 1, UTC ISO 8601 `started`, `target` of `live` or `simulator`,
and an ordered `results` array. Each entry has these fields.

| Field | Meaning |
| --- | --- |
| `check` | Unique check name |
| `group` | `safe`, `restore`, `interactive` or `destructive` |
| `status` | `pass`, `fail`, `skipped` or `not supported` |
| `seconds` | Elapsed seconds as a number |
| `expected` | Expected result as text |
| `evidence` | Reply, observation, skip reason or actual error |

A completed run exits 1 if any check failed and 0 otherwise. Review skips.
An explicit unknown engine command counts as unsupported. Other errors fail.
### Launch measurements

All three runners use [launch.py](launch.py). They open the initial display
in the orientation marked by `landscape_only` or `portrait_only` in the
[app manifest](../Compatibility/apps.json). Other packages keep the requested
shape. A later resize deliberately tests a different mode.

| Measurement | What it means |
| --- | --- |
| `first_rgb_change_ms` | First raw RGB change. This can be Android's transition picture. |
| `first_change_ms` | First sustained content change. Same as `frame_draw_ms`. |
| `frame_draw_ms` | Start of sustained visible content on the requested display. |
| `displayed_ms` | Android's own duration from an ActivityTaskManager or ActivityManager `Displayed` line in the main or system log for this package since the prelaunch guest time marker. |
| `draw_ms` | Android's duration when available, otherwise the frame estimate. |

Android knows when the activity drew. A warm launch may have no log entry.
Frame times start just before the launch request. The runner checks the
ring slot for each exact event. It compares new pictures with the last
readable picture on the active display layout before the request, including
any frames still in the event queue. Inside the central 80% of each axis, the
runner looks for two pairs of touching pixels. In one RGB channel, both pixels
in the brighter pair must be at least 24 levels above both in the darker pair.
Diagonal neighbours count. This excludes isolated noise, system bars and
slight shading on a grey launch surface.
Content must persist for 150 ms. Animated content qualifies, and a still
screen needs no repeated publication. The runner records the start of
that interval, excluding the confirmation wait.

The device suite checks frame content in memory even when Android reports a
duration. Check the adb foreground result too. A detailed splash screen can
qualify. A low-contrast app can fail. Neither timing tells you when the first
control responds.

Only the private simulator writes `launch.png`. The launch evidence keeps
the `png` field and sets it to `null` for a live runtime. Android redaction
has yet to be verified for these frames.

### Notification actions

The suite sends malformed and unknown IDs to `notifications.open` and
`notifications.dismiss`. It checks for `refused` and `stale`, then for
`locked` under keyguard. Only the simulator acts on live IDs. It posts
test alerts, checks removal after a click or dismissal, retries the
expired IDs and checks that an ongoing alert stays.

### Accessibility and text

Both runners skip opening the bridge on a live guest by default. Pass
`--allow-accessibility` only to confirm permission to read and control this
disposable guest while VoiceOver or Switch Control is active. This includes
protected windows and the open notification shade. The test client speaks
directly to the guest and relies on your confirmation. The device suite’s
private simulator needs no flag.

The suite checks `disabled` without a session and with a stale grant.
It reads `a11y.status` and skips a revoked bridge. Otherwise it opens
`a11y.connect` with the reported revision and a fresh grant.
It checks the `ready` event, `busy` on a second session, a display-local
snapshot and node references. It asks to show a view with `a11yFocus` and
checks `refused` on a window and `stale` on an absent node. Under keyguard,
the stream must report `locked` and stay quiet. Actions must return `locked`.
The session closes after the checks. With adb, the suite compares the
enabled flag and service list before and after. Opening the session allows
the usual socket timeout plus Android's 5 seconds to unbind and 10 seconds
to connect. The simulator tests the `unavailable` error.

`text.attach` checks the port range, `ready`, editor metadata or `idle`,
and ordered `applied` replies for empty commits while idle. Locked sessions
must report no editor. Android acknowledges dropped operations too. Only
the focused runner's `type` check reads the resulting value through the
accessibility tree. Reports omit tree text and editor values.

### Simulator and manual gaps

```sh
python3 -B Tests/Acceptance/device_suite.py --simulate --interactive --shutdown guest
python3 -B -m unittest discover -s Tests/Acceptance
```

The private simulator supplies Android actions and observations. It records
shutdown requests without signalling a process. The tests also inject frozen
frames, ignored density changes and sensitive clipboard echoes. CI uses the
same test discovery command. Simulation cannot establish Android behaviour.

- Check typing, VoiceOver, pointer input, rotation layout and visual quality
  in the Mac windows. Check actual sensor readings and microphone audio.
- Copying inside Android produces clipboard events. Mac writes must stay
  private. A clip over 1 MiB needs an Android source. Only the simulator
  supplies one. Check public notification delivery and Mac folder access
  from an Android app, including while locked.
- The guest has no private follow-history reader. Use a fresh guest for
  first use. Check app pages, share delivery, OBB ownership and game access
  in Android. A successful reply cannot establish those outcomes.

## Check data across a signed update

Use a disposable instance and two compatible [test releases](../../Android/Image/release/README.md#replace-a-release-and-keep-the-data).
Use the [test starter](#use-an-engine-without-named-sockets) on **every boot**
so the marker can reach `vsock.sock` and the app cannot automatically
confirm the update. Keep the same `INSTANCE` and use the starter's `RUNTIME`.
Run [`update` and `update --revert`](../../Android/Image/release/README.md#with-the-engines-update-commands)
directly on the stopped instance. Wait for the starter to exit first.

Set `OLD_FACTS` and `NEW_FACTS` to the trusted `*.facts.json` files from the
two builds. Run each marker command after Android unlocks. It leaves a small
expansion file in the guest service's own folder. Discard the instance after
the test.

1. Start the old release with fresh data and keep the printed name.

   ```sh
   marker=$(python3 -B Tests/Acceptance/release_marker.py --disposable-runtime "$RUNTIME" --facts "$OLD_FACTS" init)
   ```

2. Shut down, update and start the new release. Check the original size and
   write a larger marker while the update is pending.

   ```sh
   python3 -B Tests/Acceptance/release_marker.py --disposable-runtime "$RUNTIME" --facts "$NEW_FACTS" update "$marker"
   ```

3. Shut down, revert and start the old release. Check the original size again.

   ```sh
   python3 -B Tests/Acceptance/release_marker.py --disposable-runtime "$RUNTIME" --facts "$OLD_FACTS" reverted "$marker"
   ```

4. Repeat step 2. After the marker check passes, read `current` from
   `build/Engine/avo-vmm state --instance "$INSTANCE"`. Send
   `update-confirm <number>` with that number over the starter's
   `control.sock` and check for `ok`. Shut down and restart the new
   release. Check the larger marker survived.

   ```sh
   python3 -B Tests/Acceptance/release_marker.py --disposable-runtime "$RUNTIME" --facts "$NEW_FACTS" confirmed "$marker"
   ```

The script compares the build fingerprint, Android version, SDK, build type and
system patch date with the supplied facts. Verify the key, boot state and
rollback index separately with the engine. By default the guest reports
only the marker name and size. A same-size replacement passes that check.

### Check equal-size marker contents

In step 1, start the disposable old release and
[install and run Emulatte Probe](../Probe/README.md#collect-on-a-release-image)
from this revision before creating the marker. Leave the probe installed
across boots. Add `--probe` to **every** marker command above.
The script writes `one` in the probe's expansion folder at setup and
`two` at update. Both are three bytes.

Each time the Android picker opens, choose **Emulatte Probe** and the exact
`.obb` name printed in the terminal. Update asks twice, before and after the
write. The other phases ask once. The script checks the selected file's
length and SHA-256 after the export completes. Revert must restore `one`
and confirmation must preserve `two`. The picker reports the file name
without identifying the provider, so select it from the probe's sidebar entry.

## Focused acceptance and performance checks

The older `emulatte_acceptance.py` command below measures individual actions.
It never shuts down the VM and has its own report format.

### Try the simulator

Run the tests on Linux or macOS.

```sh
python3 -B -m unittest discover -s Tests/Acceptance
```

To inspect a report and synthetic pictures without a VM, let the runner
start and stop its own simulator.

```sh
python3 -B Tests/Acceptance/emulatte_acceptance.py --simulate --all --seconds 2 --png
```

The simulator creates private Unix sockets and real POSIX shared memory.
It changes the logical display ID on each attach and alternates RGBA and
BGRA. It shows a shaded grey transition with a bright edge before drawing
the app pattern on the next refresh.
Its timings and `ps` readings describe the simulator. Its install and export
replies need no Android UI.

### Run against Android

Use a disposable guest with `avo-vmm-dev` or the
[test starter](#use-an-engine-without-named-sockets).
Unlock Android, turn off automatic pause and close app windows.
Leave the engine running. Use one display manager at a time. Reserve an unused
app port for the runner. Keep Android System available for any prompts on
display 0.

Set `RUNTIME` to the private socket folder owned by your account. macOS limits
each complete socket path to 103 bytes. First check connectivity and read
the `apps` array in the resulting `report.json`.

```sh
RUNTIME=/path/to/runtime
python3 -B Tests/Acceptance/emulatte_acceptance.py --runtime "$RUNTIME" \
  engine list displays notifications
```

Choose a launcher activity and a point on its screen that opens an empty,
non-password text field. On a development image with adb enabled, add
`--adb "$SERIAL"` for that guest to collect Android launch times.
The focused runner only reads the guest clock and system log through
adb. Pass the activity exactly as listed. A package alone works if it has
just one launcher activity. The default is
`com.android.settings` on Android and `local.emulatte.lime` on test guests.

```sh
python3 -B Tests/Acceptance/emulatte_acceptance.py --runtime "$RUNTIME" \
  --all --activity net.gsantner.markor --port 1 --size 720x1280 --hz 60 \
  --resize 960x720 --tap 0.5 0.5 --text 'Emulatte 17' --seconds 10
```

This run briefly pauses the VM, replaces Android's clipboard, writes a generated
file to Downloads and sends input to the guest. It releases keys and touches
and attempts to unplug its display even after a failed check. Delete the test
file in Android when finished. Keep the reports private because the JSON
can contain the guest app list.

For a cold sample, force-stop the chosen app in Android Settings before the
run. For the warm sample the runner closes and reattaches the display, then
launches the same activity again. This runner cannot tell whether Android
kept the process alive. Run the same command again
after another force-stop for another pair of samples.

### Choose checks

Use `--all` or one or more names. The runner adds prerequisites in execution
order. For example, `type` needs a successful tap to focus the shared keyboard.
A failure skips dependent checks and leaves independent ones running.

| Name | What a pass means |
| --- | --- |
| `engine` | The command connection opened and a separate `subscribe` connection returned `ok`. |
| `pause` | Both runners hold pause for 100 ms and require a reported duration between 99 ms and the measured round trip plus 1 ms for rounding. |
| `list` | The service returned a positive SDK and an array of launcher activities. `first_list_ms` includes retries from the first request attempt. |
| `displays` | The service returned physical ports, logical IDs, unique IDs and panel dimensions. An empty array is valid. |
| `notifications` | `notifications.status` returned a boolean. Either permission state passes. The check never requests access. The separate device suite also checks for the `revoked` code when access is off. |
| `clipboard` | `clipboard.set` succeeded and `clipboard.get` refused sensitive text. The current guest has no code for this refusal, so a change to its error text can fail the check. |
| `import` | The guest accepted 65,537 random bytes and returned a Downloads name. JSON records the source size and SHA-256. The simulator also returns its own size and hash for comparison. Android returns only a name. |
| `export` | The selected file matched this run's import by name, byte count and SHA-256. The runner checks the final success frame and discards the bytes. |
| `install` | The service confirmed installation of one standalone APK. Supply a trusted file and its package name. |
| `attach` | The engine accepted a mode on a free port and the guest reported one matching, nonzero display ID at the requested size. The guest cannot confirm Hz. |
| `launch` | Android accepted the requested package and activity on the logical display ID resolved from the port. |
| `frame` | The app met the shared visible-content rule. The flat Linux diagnostic only checks frame transport. |
| `picture` | The frame has interior contrast after the transition. |
| `tap` | The engine accepted a press and release and a subsequent picture differed. Animation alone can cause a change. Choose a still screen. |
| `type` | The same focused field contains exactly the requested text after the raw US key events. The runner skips typing without `--allow-accessibility`, a matching editor and an empty, non-password field. |
| `fps` | The runner counted the selected port's frame events over `--seconds`. A static display can produce zero. |
| `usage` | `ps` reported CPU percent and resident KiB for `avo-vmm` or `avo-vmm-dev`. Supply the engine's `--pid` if peer lookup fails. With `--simulate` the runner measures its own process. |
| `resize` | The guest reported the new mode and a new layout event, validated ring header and fresh frame agreed with it. |
| `replug` | The port disappeared and returned at the original size. The engine sent `frames-off` if it had published a layout. For an idle display, removal waits out `--timeout` to catch delayed layouts. |
| `warm` | The same activity launched again on the reattached display. A fresh frame at the original size met the same rule as the cold launch. |
| `locked` | Launch failed with the explicit top-level `code` value `locked`. A generic refusal fails. |

Use ports 1 to 15, sides of 64 to 8192 pixels and 24 to 240 Hz. Tap coordinates
are fractions from the top left, with `1 1` at the bottom right. The default
sample lasts five seconds. Socket and event waits default to ten seconds
each. During startup, `list` retries connection failures every 500 ms for up
to 60 seconds. Adjust `--timeout` and `--startup-timeout` for a slower boot.

### Checks with Android prompts

Without `--interactive`, the runner skips install and export. Run these
separately to make the prompts easier to follow.

```sh
python3 -B Tests/Acceptance/emulatte_acceptance.py --runtime "$RUNTIME" \
  --interactive install --apk /path/to/app.apk --install-package org.example.app
python3 -B Tests/Acceptance/emulatte_acceptance.py --runtime "$RUNTIME" \
  --interactive export
```

Approve installation in Android System. For export pick the filename printed
by the runner. Neither prompt has a deadline. Control-C closes the connection.
An installation already confirmed may finish.

On Android, `--all` skips the lock check unless `--interactive` lets it prompt
you to lock the screen. To test a guest already locked after its first unlock,
run `locked` alone with `--activity`. If the guest is unlocked, that command
can launch the app. The simulator and [Linux diagnostic](../KernelGuest/README.md)
support `test.lock`, so the runner sets and restores the fixture lock itself.
The diagnostic paints solid colours and lacks Android sharing services.
Use `engine pause list displays attach launch frame resize replug warm locked`
for that guest.

### Read the report

Every run creates a new private directory with `report.md` and `report.json`.
Choose a new path with `--output`. With `--simulate`, add `--png` to save
synthetic frames from the `frame`, `picture`, `tap` and `resize` checks.
With `--runtime`, the runner checks frames in memory and rejects `--png`
before connecting, even when the supplied path belongs to a separate simulator.

A busy ring may already contain a later frame when copied. The reader checks
the publication counter before and after the copy and drops a slot that the
producer may have started to reuse.

Exit status 0 means no check failed. Inspect skips for unavailable host
features and checks that need interaction. Status 1 means a check failed.
Status 2 indicates invalid arguments or a problem creating the report directory.

The measurements use the `cold_` and `warm_` prefixes with the fields in
[Launch measurements](#launch-measurements). Use `cold_draw_ms` and
`warm_draw_ms` in place of the old first-frame timers. FPS counts engine events, which can
differ from Metal presentations and in-game FPS. CPU and RSS are one sample
using the host's `ps` conventions. RSS differs from macOS physical footprint.

The [guest README](../../Android/GuestService/README.md) requires `error` on
failure. [GuestClient.swift](../../Shared/PlayerCore/GuestClient.swift) accepts
a missing message and supplies a fallback. The runner follows Swift and checks
the lock code separately.

## Virtual window fixture

Run `python3 -B -m sim --vdm` here to advertise the optional streams. The default simulator answers both with `unknown operation`. The fixture models confirmation, association reuse, control, input, frame bytes and lock teardown. It uses test pictures. Run [Gate 2](../../Android/GuestService/vdm/Gate2.md) against its runtime folder with `--image` and `--no-adb`. The ordinary device suite covers the base operations.

## Search for sequences that break an update

[update_search.py](update_search.py) runs the engine's own instance code and the simulator of the
UI smoke test on real files. It tries sequences of installs, updates, starts, confirms, returns,
interruptions, copies and moved folders, and checks each step against
[update_model.py](update_model.py). The rules there come from the
[engine guide](../../Tools/Engine/README.md#instance-storage) and not from the engine's code.

| Rule | What has to hold |
| --- | --- |
| P1 | No data that a start wrote is deleted, unless the person gave it up with a confirm or a return by hand. That covers the data as it was at that moment |
| P2 | A refused command changes no name, size or content. What has to be refused is refused, and a held instance answers `busy` |
| P3 | If the folders are not the ones that belong to the manifest, `state` says `damaged`, and no command removes anything |
| P4 | A start boots one whole release with its own data or is refused. After nothing but interruptions it is not refused |
| P5 | The instance's seed, the file `identity`, is written by a start that goes ahead and by nothing else. No command changes it or takes it away, except an adopt that is told that the instance is a copy, and that one takes the seed before it takes the instance, wherever it is cut off. Android never runs without one |

CI runs it on Linux with the engine checkout that the job makes. To run it yourself, you need Rust
and `libcrypto.so.3`.

```sh
Tools/Engine/engine-source.sh checkout "$engine_dir"
python3 -B Tests/Acceptance/update_search.py "$engine_dir/engine/hvf"
python3 -B Tests/Acceptance/update_search.py --simulator-only
```

It prints each broken rule with the shortest steps that show it. Give them to `--steps` to run just
those. In a test, `update_search.run(steps, here)` does the same with a `here` from
`update_search.world`.

The bounds are at the top of `update_search.py`. They are fixed numbers, and the random part has a
fixed seed, so every run does the same. CI ends the search after 480 seconds. That is a failure and
means that the bounds are too high. The limit was 240 seconds until the search grew from 40,629 to
69,008 worlds and took 216 seconds on a hosted runner. For longer sequences and more of them, use `--long` or set
`UPDATE_MODEL_LONG`, and choose another `--seed`.

The adopt of a copy, which takes the seed away, is a step in the parts that try everything and in
the random sequences. It is left out of the four parts about moved folders, copied manifests and
saved manifests. The seed has no part in which folder is which, and with that step every world of
those parts would come twice, with a seed and without: 121,459 worlds in place of about 63,000,
and about twice the time. P5 is checked after every command of every part all the same.

Moves of a folder in the middle of one operation are outside the engine's promise. The search tries
them too, and reports what happens without failing.

It can't show what APFS clones do, because on Linux a clone is a copy. Nor does it cut the power.
An interruption ends the engine between two changes, and everything before that is on the disk.
Android is a few bytes in each data disk. The images are signed by nobody, so a wrong key or an old
release is only a word in a file.

## One table of scenarios for the engine and its simulator

[instance_scenarios.json](instance_scenarios.json) is a list of scenarios, each a list of steps with
the answer that has to come of it. [test_instance_scenarios.py](test_instance_scenarios.py) runs the
same table against the engine's instance code and against the simulator of the UI smoke test, and
holds both to the same answers. So the simulator cannot drift from the engine without a scenario
saying so. The machines are those of the search above: one command at a time on real files.

The table has the findings of the reviews as scenarios, among them a going back and a confirm that
were cut off and whose folder was used elsewhere since, disks that Android used under an older
manifest, refusals that have to leave every byte, and an adoption that is cut off before its record.
A step in the middle of an operation is not a number, because the two sides make different numbers
of changes. It is the first place after which the lines under `when` hold. The file's head says what
a step can be.

Both halves run on Linux, like the search. The engine half needs the engine checkout that the CI
job makes. To run it yourself, set `RUNNER_TEMP` to a folder with that checkout under `engine`.
