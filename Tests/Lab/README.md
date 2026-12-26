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
