# Emulatte lab tests

This standalone debug APK (`org.local.emulatte.lab`) runs only on development
images. It is never an image input. The release audit rejects the package even
if someone renames or signs the APK again.

| Fixture | Purpose |
| --- | --- |
| Native EditText, Compose BasicTextField and packaged WebView | Reveal and hide a synthetic password, compare focus and ordinary fields on sign-in and sign-up forms, start sharing with the password already visible, repeat with animation |
| Browser page | Run the same HTML in a separate browser through a temporary adb reverse forwarding rule |
| LazyColumn and web list | Scroll through 1,000 password inputs in five-row steps |
| Nested SurfaceControlViewHosts | Reach a native form two embedding levels below the app window |
| Large tree and file worker | Pause a large snapshot and a write to the lab's zero-filled file during a PIN lock |

The only app permission is `android.permission.POST_NOTIFICATIONS`. The lock
case posts public synthetic notifications before, during and after lock.
The worker uses Android's document picker for access to `lab.bin`. It checks
the selected URI and never opens a Mac path. The web page uses no network
resources. WebView loads it from APK assets. The browser uses the same page
served on loopback by the runner.

## Run one session on the Mac

Allow **6–12 minutes** after installation on a responsive guest. This is an
estimate. The focus exercise alone needs at least 50 seconds, the forms at
least 75 seconds and the lists 398 scroll actions. Budget additional time for
a reboot and PIN entry. The Mac needs Python 3.9 or newer and adb. No Android
SDK build tools are needed there.

Use a fresh, disposable development instance with a PIN set to lock immediately
when the screen turns off. Use a development engine, user 0 and the stock
development guest. Keep Android System available. Disable automatic pause.
Close other display managers, sharing sessions, notification mirrors and Mac
folder shares. Keep VoiceOver or Switch Control active. Use only synthetic
data. The runner checks the engine features, guest build type and adb build
fingerprint. Check the serial too, since identical builds can share a fingerprint.

Set `SOURCE` to this repository at the commit in the bundle, `RUNTIME` to
the engine's private socket directory, `SERIAL` to this guest's adb serial and
`BUNDLE` to the extracted `emulatte-lab` artifact. Start unlocked. Execute
the installation as one block so that any failed preflight stops the block.

```sh
(
  set -e
  cd "$BUNDLE"
  shasum -a 256 -c SHA256SUMS
  test "$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git -C "$SOURCE" rev-parse HEAD)" = "$(cat source-commit.txt)"
  python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" displays
  adb -s "$SERIAL" install -t -g EmulatteLab.apk
  adb -s "$SERIAL" install -r --allow-persistent EmulatteGuestService-lab.apk
  adb -s "$SERIAL" reboot
)
```

**First PIN entry** — unlock Android System after reboot. Wait for the home
screen. The command below confirms accessibility access and temporary
notification access for this disposable guest. A revoked grant stops the
run. No app names, activity names, node IDs or test credentials are needed.

```sh
umask 077
LAB_DIR=$(mktemp -d)
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases --allow-accessibility --allow-notifications > "$LAB_DIR/session.jsonl"
```

**Second PIN entry** — in the last case the runner locks the device, waits
for the sharing checks, wakes the screen and prints `Enter the PIN in Android
System now.` Only then enter the PIN in Android System. Never type it into
the terminal. The runner waits for a fresh tree and public post. On exit it
closes its own shares, stops the fixture, removes the panel and temporary
forward, restores the trace tag and revokes listener access it enabled.

```sh
python3 - "$LAB_DIR/session.jsonl" <<'PY'
import json, sys
with open(sys.argv[1]) as stream:
    for row in map(json.loads, stream):
        if row.get("event") in {"complete", "forms", "marks", "clear-text", "unavailable",
                                "typing-end", "page-focus", "reconnect", "paused", "resumed"}:
            print(row)
PY
```

Check for seven completed cases and inspect every `unavailable` and
`clear-text` row. Completion means the exercise ran. A clear-text row means
the synthetic password reached the wire. The report records counts, IDs,
flags and timing without saving app text, notification bodies or the PIN.
Discard the instance and delete the private report when done.

| Case | What to check |
| --- | --- |
| `fields` | `sample` reports focus, keyboard input type, masked value status and whether the ID survives reveal and hide. |
| `timing` | 50 moves alternate between another field and a button. Missing keyboard starts are null. A separate ten-character input measures restarts. |
| `forms` | 25 sign-ins and 25 sign-ups cycle through native, Compose and WebView. Compare ordinary fields masked one second after focus moves and at the end, out of 75 at each point. |
| `revealed` | Compare first focus and exposure on still and animated forms. A tick every 300 ms keeps accessibility events active. WebView and an installed browser are recorded separately. `page-focus` measures a host-observed interval. Coalesced transitions are invisible. |
| `lists` | Each list advances five rows at a time to 996–1,000. Compare new exact mark counts with 1,000. Android can reuse view IDs. |
| `nested` | Compare the inner password and sibling before and after reconnect. Restarting accessibility can give the window a new ID. |
| `lock` | The picker opens the synthetic Mac root. The worker holds a 16 MiB file open. The runner pauses the first write chunk and a 240-row snapshot, then checks a fresh read and write fail while locked. A frame can already be buffered when the reader pauses. |

To repeat one case, put its name immediately after `cases`. Each run chooses
a free port for a 720 × 1280 panel at 60 Hz. Automated steps use the lab's
10 second timeout, configurable before `cases`. The runner checks worker
status every 100 ms and waits 500 ms for a focused editor to settle.
The browser case needs an installed, ready-to-use Chromium browser. It uses
an ephemeral loopback port and serves only the packaged HTML at a random path.
If a supported browser is absent or blocked by onboarding, the report marks
the browser unavailable. It never accepts first-run terms. Log approval
checks remain [separate](../Acceptance/README.md#log-request-and-retry-checks).

## Collect binaries on a builder

Use a clean checkout of the desired commit on Linux x86-64 with JDK 21,
Python 3, curl, unzip, the [guest build prerequisites](../../CONTRIBUTING.md)
and Android SDK platform 35 and build tools 35.0.0 under `ANDROID_HOME`.
The Android guest workflow runs the same collector and publishes the
`emulatte-lab` artifact. The Gradle distribution is pinned by SHA-256.
Keep the work folder private and outside the repository.

```sh
revision=$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git rev-parse HEAD)
python3 -B Tests/Lab/collect.py "$revision" "$work"
(cd "$work/lab-$revision" && sha256sum -c SHA256SUMS)
```

Transfer only the contents of `$work/lab-$revision` to the Mac or an orphan
`lab/` branch. The collector never pushes. Each bundle has five APKs, the
source commit, install instructions and checksums. Never publish the build
directory or its caches. The APK signing keys for standalone apps are local
to the build. The instrumented guest has the development platform signature.
The build applies the timing and mark patches only in a temporary source
directory. The instrumented guest uses this commit's bounded password store
and counts additions to it across sessions. It has the same 8,192-key window
and 65,536-record overall budgets as the guest in the source tree.
