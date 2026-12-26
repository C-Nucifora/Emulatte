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
directory. On the earlier harness base the mark set only grows, so its size
counts all insertions. On the bounded guest a separate counter tracks them.
