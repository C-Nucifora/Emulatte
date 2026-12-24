# Emulatte acceptance checks

Run these checks from the repository root with Python 3.9 or later. They use
the standard library. Neither runner boots Android.

## Run the device suite

Use a disposable, running guest. Unlock user 0. Disable automatic pause, close
app windows and stop other display managers and clipboard watches. Start with
motion, GPS sharing and the microphone off. The engine cannot report their
previous values. Keep Android System available on display 0. Set `RUNTIME` to
the private engine socket directory and `SERIAL` to this same guest.

```sh
python3 -B Tests/Acceptance/device_suite.py --runtime "$RUNTIME" --adb "$SERIAL"
```

Budget one to three minutes for the default run on a responsive guest. This
is an estimate. Nobody has timed the live path. A simulator run takes about
1.5 seconds on Linux. Each missing event can add a full timeout. Human prompts
have no deadline.

The default runs safe checks and checks that restore their changes. It sends
invalid requests and tests protected packages, including refusal of removal.
It never approves prompts. It unplugs only the display it added, restores its
density before removal, resumes after pause, turns feeds off, and removes its
own test files. Use a fresh guest because opening activities can affect task
history. The engine cannot restore a previous GPS fix. Keep reports private.

For OBB access, allow the guest service to install unknown apps on an ongoing
basis and restart Android first. Grant notification access to test the listener.
See the [guest instructions](../../Android/GuestService/README.md).

### Options

- Omit `--adb` to run without adb. The runner skips checks that cannot observe
  or restore state. It reads settings, time, package names, Downloads, resumed
  activities and logcat. It uses adb writes only to restore automatic time,
  remove a previously absent time format and delete this run's Downloads.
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
  the control peer after checking its executable. With `--shutdown parent`,
  exit the engine's parent when prompted. Each path needs its own boot.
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
| `evidence` | Reply, observation, relative PNG path in text, skip reason or actual error |

A completed run exits 1 if any check failed and 0 otherwise. Review skips.
An explicit unknown engine command counts as unsupported. Other errors fail.
A launch pass means pixels changed. Check `launch.png` and the optional adb
activity observation to rule out unrelated redraws.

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
- At `39d8ad3`, the guest README lists `text.attach`. The Java dispatcher
  lacks that case. Commit `e3178a8` adds it. A rejection fails the check.
- Copying inside Android produces clipboard events. Mac writes must stay
  private. A clip over 1 MiB needs an Android source. Only the simulator
  supplies one. Check public notification delivery and Mac folder access
  from an Android app, including while locked.
- The guest has no private follow-history reader. Use a fresh guest for
  first use. Check app pages, share delivery, OBB ownership and game access
  in Android. A successful reply cannot establish those outcomes.

## Focused acceptance and performance checks

The older `emulatte_acceptance.py` command below measures individual actions.
It never shuts down the VM and has its own report format.

### Try the simulator

Run the tests on Linux or macOS.

```sh
python3 -B -m unittest discover -s Tests/Acceptance
```

To inspect a report without a VM, start the simulator in one terminal.

```sh
cd Tests/Acceptance
python3 -B -m sim
```

In a second terminal at the repository root, use the path it printed.

```sh
python3 -B Tests/Acceptance/emulatte_acceptance.py --runtime /path/printed/by/sim \
  --all --seconds 2 --png
```

Press Control-C in the first terminal to stop it. The simulator creates private
Unix sockets and real POSIX shared memory. It changes the logical display ID
on each attach, alternates RGBA and BGRA and draws a pattern after launch.
Its timings and `ps` readings describe the simulator. Its install and export
replies need no Android UI.

### Run against Android

Use a disposable guest. Follow [First run](../../Docs/FirstRun.md) to start
the engine. Unlock Android, turn off automatic pause and close app windows.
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

Choose a launcher activity and a point on its screen that opens a text field
or causes another visible change. Pass the activity exactly as listed. A
package alone works if it has just one launcher activity. The default is
`com.android.settings` on Android and `local.emulatte.lime` on test guests.

```sh
python3 -B Tests/Acceptance/emulatte_acceptance.py --runtime "$RUNTIME" \
  --all --activity net.gsantner.markor --port 1 --size 720x1280 --hz 60 \
  --resize 960x720 --tap 0.5 0.5 --text 'Emulatte 17' --seconds 10 --png
```

This run briefly pauses the VM, replaces Android's clipboard, writes a generated
file to Downloads and sends input to the guest. It releases keys and touches
and attempts to unplug its display even after a failed check. Delete the test
file in Android when finished. Keep the reports private. Screenshots may
contain personal content and the JSON can contain the guest app list.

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
| `pause` | The engine acknowledged both commands and emitted `paused` and `resumed` with a duration. |
| `list` | The service returned a positive SDK and an array of launcher activities. `first_list_ms` includes retries from the first request attempt. |
| `displays` | The service returned physical ports, logical IDs, unique IDs and panel dimensions. An empty array is valid. |
| `notifications` | `notifications.status` returned a boolean. Either permission state passes. The check never requests access. |
| `clipboard` | `clipboard.set` succeeded and `clipboard.get` refused sensitive text. The current guest has no code for this refusal, so a change to its error text can fail the check. |
| `import` | The guest accepted 65,537 random bytes and returned a Downloads name. JSON records the source size and SHA-256. The simulator also returns its own size and hash for comparison. Android returns only a name. |
| `export` | The selected file matched this run's import by name, byte count and SHA-256. The runner checks the final success frame and discards the bytes. |
| `install` | The service confirmed installation of one standalone APK. Supply a trusted file and its package name. |
| `attach` | The engine accepted a mode on a free port and the guest reported one matching, nonzero display ID at the requested size. The guest cannot confirm Hz. |
| `launch` | Android accepted the requested package and activity on the logical display ID resolved from the port. |
| `frame` | A new frame event arrived after launch and the runner copied a frame from a matching AVOF ring. |
| `picture` | The frame contains at least two RGB colours. The fourth byte is ignored. |
| `tap` | The engine accepted a press and release and a subsequent picture differed. Animation alone can cause a change. Choose a still screen. |
| `type` | The engine acknowledged Linux key presses and releases for US keyboard positions. Check the actual text in Android. |
| `fps` | The runner counted the selected port's frame events over `--seconds`. A static display can produce zero. |
| `usage` | `ps` reported CPU percent and resident KiB for the engine socket peer. Supply `--pid` if peer lookup fails. |
| `resize` | The guest reported the new mode and a new layout event, validated ring header and fresh frame agreed with it. |
| `replug` | The port disappeared, the engine emitted `frames-off` and the reattached display supplied a new layout and frame at the original size. |
| `warm` | A second launch after replug produced a fresh frame. |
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
Choose a new path with `--output`. Add `--png` for snapshots of the first
readable frame, the non-flat picture, the result of the tap and the resize.
A busy ring may already contain a later frame when copied. The reader checks
the publication counter before and after the copy and drops a slot that the
producer may have started to reuse.

Exit status 0 means no check failed. Inspect skips for unavailable host
features and checks that need interaction. Status 1 means a check failed.
Status 2 indicates invalid arguments or a problem creating the report directory.

The launch timer starts just before sending `launch`, after the vsock
handshake. It stops at the first matching frame event and includes any splash
screen or unrelated redraw. This measures a different endpoint from the first
usable control in the manual walkthrough. FPS counts engine events, which can
differ from Metal presentations and in-game FPS. CPU and RSS are one sample
using the host's `ps` conventions. RSS differs from macOS physical footprint.

The [guest README](../../Android/GuestService/README.md) requires `error` on
failure. [GuestClient.swift](../../Shared/PlayerCore/GuestClient.swift) accepts
a missing message and supplies a fallback. The runner follows Swift and checks
the lock code separately.
