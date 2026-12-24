# Emulatte acceptance checks

Run these checks from the repository root with Python 3.9 or later. They use
the standard library and connect to an existing engine. They never boot or
shut down a VM.

## Try the simulator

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

## Run against Android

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
launches the same activity again. Protocol v1 cannot force-stop an app or
check whether Android kept its process alive. Run the same command again
after another force-stop for another pair of samples.

## Choose checks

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

## Checks with Android prompts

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

## Read the report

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
