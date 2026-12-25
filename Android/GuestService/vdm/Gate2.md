# Gate 2 on Android 17

## Lab image with virtual windows

Use a disposable [lab image](../../Image/remix/README.md#virtual-windows) with SELinux enforcing. The [source build](../../Image/README.md#virtual-windows) uses the same option. Keep public test keys and adb off untrusted networks. Never put personal accounts in the test VM.

1. Boot with fresh data. If you have adb, run `adb devices` and export ANDROID_SERIAL for the intended guest. Unlock display 0. Use the Mac's Android Runtime socket folder as RUNTIME.
2. Keep the Android Settings launcher enabled for the drag checks. Install Markor and Cromite on user 0. Check `adb shell pm path net.gsantner.markor` and `adb shell pm path org.cromite.cromite`. Complete their first-run prompts and make Cromite the default browser. Close any existing physical app windows. Disable automatic pause during this test.
3. Run the gate with Python 3 on the engine machine. The image route skips installation, reboot, role commands and settings changes. The driver still sends input and sleeps and wakes the guest when adb is available.

```sh
out=$(mktemp -d)
Android/GuestService/vdm/gate2.sh --image "$RUNTIME" --script "$out"
```

Without adb append `--no-adb`. The driver skips checks that depend on shell observations or input. On a fresh image, watch display 0 for the [streaming confirmation](README.md#association-and-policy). Try declining once. Expect a session failure and no virtual device. Run again with a fresh output folder and approve. The next session should reuse the association without a prompt. The ordinary 20-second reply timeout includes the prompt. Use `--timeout` if you need longer.

Use `--probe` in place of `--script "$out"` to check for the streams without starting a session. Check the `vdm` word in `image.info` separately. If the IME row fails, record Android's hardware keyboard setting. The integrated gate leaves it alone.

## Older development images

Use this route only for a disposable userdebug image with the original platform-signed privileged guest service. A standalone install on stock Android lacks the domain, system identity and role eligibility. This route pre-creates the association and cannot test first-use consent.

The `Android guest` workflow builds, signs and checks the APK. From the commit you want to test, run the following with `gh` signed in.

```sh
work=$(mktemp -d)
run=$(gh run list --workflow 'Android guest' --commit "$(git rev-parse HEAD)" --status success \
    --limit 1 --json databaseId --jq '.[0].databaseId')
gh run download "$run" --name emulatte-vdm-gate-apk --dir "$work"
(cd "$work" && shasum -a 256 -c EmulatteGuestService-vdm.apk.sha256)
apk="$work/EmulatteGuestService-vdm.apk"
```

The artifact also holds `signer.txt`, `badging.txt` and `source-commit.txt`. The signer is the AOSP development platform certificate, SHA-256 `c8a2e9bccf597c2fb6dc66bee293fc13f2fc47ec77bc6b2b0d52c11f51192ab8`. Google publishes its private key with the source under `build/make/target/product/security`, so anyone can sign with it. Never install this APK on a guest that holds real accounts.

To build the artifact on x86-64 Linux with the [repacker tools](../../Image/remix/README.md#build-on-linux), run the same check as CI.

```sh
python3 -B Android/Image/remix/check_guest.py "$work" --vdm
apk="$work/gate/EmulatteGuestService-vdm.apk"
```

The APK targets Android 17 with version code 37. D8 uses minimum API 36 to avoid its warning about 37. JNI targets arm64 API 35 with 16 KiB alignment. With the same apps and runtime folder as above, run the update route.

```sh
out=$(mktemp -d)
Android/GuestService/vdm/gate2.sh "$apk" "$RUNTIME" --script "$out"
```

If the APK changed, the [setup script](gate2.sh) reboots Android immediately after installation and exits with status 2. Wait for Android to boot, unlock display 0 and set `RUNTIME` to the new socket folder. Repeat the same command with the same APK and output path. No gate rows run before this reboot.

The setup script stops with a reason when a precondition fails. It does the following.

- Checks for `userdebug`, `Enforcing`, current user 0 and the installed system app.
- Installs the update with `pm install -r --allow-persistent`, unless the same file is already installed.
- Adds the package to `android.app.role.COMPANION_DEVICE_NEARBY_DEVICE_STREAMING` and creates a self-managed association for it, unless one exists. `cmd companiondevice associate` has two grammars, chosen by the `cmd_options` build flag. The script tries the option form first, which fails without side effects where Android expects positions, then the positional form with a dummy locally administered MAC.
- Prints which of the five VDM permissions `dumpsys package` reports as granted. This is evidence only.
- Wakes display 0 and sets `show_ime_with_hard_keyboard` to 1 for the IME row.
- Checks whether the running service has the VDM streams. Killing the persistent process loaded the old system image copy during the device run. If the installed APK already matches but the old process answers, the script reports that and stops to avoid a reboot loop.
- Starts the [driver](gate2.py) with the options you gave.

The role grants device creation. The platform signature supplies the signature permissions. These are not runtime permissions for `pm grant`. A non-debuggable image needs the integrated APK and grants. Do not disable SELinux.

### What the scripted mode checks

`--script` runs without a GUI. It opens logical windows 17 and 42 at 540 by 900, launches Markor and Cromite, then sends touches and keys. Gate 2 cannot establish whether Android has redacted these displays. It measures frames in memory and never saves images. The report gives dimensions, sequence numbers, distinct colour counts and pixel changes. A nonblank frame or a change alone cannot prove which app drew it or what appeared.

Each check prints `PASS`, `FAIL` or `SKIP` with its evidence. The script exits 0 when nothing failed. Use a fresh output folder for each run. It contains `report.txt` and `messages.jsonl` with control messages and frame headers. With adb, it also contains logs and dumps of the displays, input devices, virtual devices, windows, package grants and associations. Keep these diagnostics private.

The revised gate has only run against the simulator. Checks that need adb are skipped with `--no-adb`. `--timeout` sets the longest wait for one reply, event or frame, 20 seconds by default. `--settle` sets how long a window must stay still before its picture is judged, 1 second by default. Raise both on a slow renderer.

| Row | Scripted checks | What a person still judges |
| --- | --- | --- |
| Connect and launch | `apps`, `session`, `open.17`, `open.42`, `open.displays`, `open.*.stream`, `launch.*`, `top.*`, `frame.*`, `pixels.*`. The control `ready` names one association and device. The two windows get different Android displays. Each frame stream answers `ready` and delivers a frame. Each launch produces a `top` for its package. The settled picture has more than one colour. | In `--view`, check that each window shows the right app, upright, with correct colours. |
| Confirm routing | `routing.displays` and `routing.devices` find both displays and all four input devices by name in `dumpsys display` and `dumpsys input`. `keys.42` taps the top of the browser and types `emulatte`. `keys.isolated` needs window 17 unchanged meanwhile. | Type in the live browser address bar and in Markor. Check that only the selected field changes. |
| Scroll | In the second session, `touch.17` and `touch.42` open Settings in turn. Each waits for Settings on its display and a settled picture, then drags up the list. The `scroll.open.*` and `scroll.close.*` rows check the windows and frame streams. | A pixel change cannot prove the list moved. Checking that needs a live Settings window, which `--view` does not open. |
| IME | `ime.local` and `ime.hide` check that Android accepts each policy and report frame measurements after a tap on the address bar. | Tap the live address bar. Check that F2 shows the keyboard and F3 hides it. |
| Back | `back.key` presses Back in the browser up to eight times and needs an `empty` event, a new top activity or a visible change. `back.empty` needs the `empty` event. `close.42` and `close.42.stream` need the close reply and frame EOF. | If `back.empty` fails, repeat Back in the live browser. Record whether the app only put its task in the background. |
| Cross-app launch | adb starts a Cromite page on Markor's display. `blocked.event` needs a `blocked` event for Cromite with a ticket. `replay.open.43`, `replay.43`, `top.43`, `frame.43` and `pixels.43` open window 43 and replay the ticket into it. `replay.source` needs Markor to stay in 17. | In the live Markor window, open a note containing `https://example.org/` and tap the link. A chooser or a reused task is a different result. |
| Result-bearing picker | None. | Open Markor's system document picker and choose a harmless test document. Expect DocumentsUI in 17 and a return to Markor with the selection. A `blocked` without a ticket cannot be replayed. |
| Resize | `resize.17` resizes window 17 to 720 by 1000. `resize.17.stream` and `resize.17.frame` need a frame of that size on the new generation. `resize.17.touch` sends a touch at the new corner. | Check the layout in a live client that supports resizing. The fixed-size Tk windows cannot show this step. |
| Lock and disconnect | `disconnect.streams`, `disconnect.displays` and `disconnect.devices` end the first session and need frame EOF and no Emulatte display or input device. `session.again` and `session.association` need a new session on the same association. `lock.session`, `lock.streams` and `lock.displays` send KEYCODE_SLEEP and need the guest to end the session. `unlock.session` and `unlock.association` wake display 0 and connect again. | On a guest with a PIN, lock it and confirm that the live windows close. |
| GPU mode | `gpu.open.17`, `gpu.launch.17` and `gpu.frame.17` open a GPU window in the second session and need a frame with a nonzero resource and no payload. | The driver releases those frames without reading a ColorBuffer. Only an engine copy and a visual check can prove the handle. |
| Policy | `policy.node` needs a `gpu_device` label on `/dev/dri/renderD128`. `policy.denials` needs no `avc: denied` line for `player_guest_app` since the run began. | Read `logcat-vdm.txt` for other errors from `EmulatteVDM`, `VirtualDevice` and `CDM_`. |

The Markor and Cromite start screens can be too short to scroll. The gate closes their session before opening the Settings windows because Android binds each window to one package. It closes each Settings window before reusing its number. A missing Settings launcher skips both drags. The existing reaction check needs more than 972 of 486,000 pixels to change within 4 seconds. A ripple or animation can also change pixels.

A browser can keep its task after the last Back and fail `back.empty`. Treat a failed `lock.session` as a guest fault. The [display listener](README.md#lock-detection) must catch display 0 sleeping even on a guest without a credential or a screen-off broadcast.

A successful Gate 2 needs the scripted checks and the rows below, under enforcing SELinux.

## Rows that need a person

Use Python 3 with Tk 8.6 or newer for live, clickable app windows. Check with `python3 -c 'import tkinter; print(tkinter.TkVersion)'`. The windows load each CPU frame from memory, which the Tk 8.5 that ships with macOS may not support.

```sh
Android/GuestService/vdm/gate2.sh --image "$RUNTIME" --view
```

Click to touch and type to send keys. F2 requests the local IME and F3 hides it. Escape is Back. Closing a Tk window closes its Android display. End session closes the control stream. Use the last column of the table for visual checks. Record any checks you could not observe as unverified.

Omit every mode option to print events and drain CPU frames without Tk. `--gpu` does the same with GPU windows.

Run the [redaction check](../../../Tests/VdmRedaction/README.md) separately with the live windows closed. It needs only the colour fixture and a CPU frame stream. Repeat lock and wake in `--view` with a PIN and without a lock screen. The windows must close in both cases.

## After the gate

The role and association persist. Only the older update route leaves an APK update and sets `show_ime_with_hard_keyboard` to 1. Discard the test data disk after collecting evidence.

## Host checks

```sh
sh Tests/GuestService/run.sh
CXX=clang++ sh Tests/GuestService/run-vdm.sh
python3 -B -m unittest discover -s Tests/Android
```

These require JDK 17 or later, a C++17 compiler and Python 3. They cover the original guest logic, padded pixel rows, coordinates, touch pressure, lease retirement, replay tickets, frame stream teardown, manifest grants, the setup script against a simulated adb, and the driver's plain, GPU and scripted modes against a simulated guest. They do not exercise Android, graphics hardware or the interactive Tk windows.
