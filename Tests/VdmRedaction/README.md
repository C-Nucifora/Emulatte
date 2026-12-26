# Check redaction on a virtual display

You can run the host tests at the end of this page without Android. They
check the protocol and synthetic colours. They cannot verify redaction on a device.

A device check needs a disposable Android 17 [Gate 2 lab image](../../Android/GuestService/vdm/Gate2.md)
with virtual windows enabled, SELinux enforcing and no personal accounts or data.
The repacker offers `--vdm`, but the developer engine requests permissive mode.
The release image audit rejects virtual windows. The repository has no documented
build that meets both requirements.

Before continuing, check that `adb shell getenforce` prints `Enforcing` on the
lab guest. Otherwise stop here and leave capture unverified. Close other gate
clients. Only the colour fixture needs to be installed.

## Build and run

On x86-64 Linux, use the [repacker tools](../../Android/Image/remix/README.md#build-on-linux)
and a private work directory outside the checkout.

```sh
python3 -B Android/Image/remix/check_guest.py "$work" --redaction
```

The build signs `VdmRedaction.apk` with a fresh disposable key. The app requests
no permissions. It stays out of both the guest service and the image. Install
the APK on the intended lab guest as user 0. Use fresh guest data if a previous
build signed with another key is installed.

```sh
adb install --user 0 "$work/VdmRedaction.apk"
```

Unlock Android display 0. On the engine machine set `RUNTIME` to the running
engine's socket directory. Run the checker without the scripted gate or adb.

```sh
python3 -B Tests/VdmRedaction/check.py "$RUNTIME"
```

Approve the Android streaming prompt on display 0 if it appears. The checker
uses Gate 2's 20 second timeout and one second settle interval by default.
Use `--timeout` for a longer consent or frame wait and `--settle` to adjust
the observation interval. Keep the result lines and the image and renderer
revisions. The checker writes no pictures, logs or frame data to disk.

## Expected output

The checker opens a fresh 540 by 900 CPU window, launches the fixture, checks
the top activity and sends A key presses on that window's virtual keyboard.
The fixture refuses display 0 and displays with secure output capability.
It replaces each layer with a new one and sets protection before attachment.

| Scene | Visible background | Test rectangle | Expected centre |
| --- | --- | --- | --- |
| window.control | Green | Ordinary blue panel window | Blue |
| window.secure | Green | Red panel window with `FLAG_SECURE` | Black |
| window.replaced | Green | New ordinary yellow panel window | Yellow |
| child.control | Cyan | Ordinary blue SurfaceView | Blue |
| child.secure | Cyan | Magenta SurfaceView with `setSecure(true)` | Black |
| child.replaced | Cyan | New ordinary yellow SurfaceView | Yellow |

Each row needs a new frame with the expected solid centre and both background
strips. A missing layer exposes the background. A black display loses the
strips. A blocked launch, a missing CPU payload or stale black pixels during
replacement fail the check. Every received frame, including transitions, must
be free of exact red and magenta pixels. Alpha is ignored.

Require six PASS lines and exit status 0. A failed or unavailable check leaves
capture unverified. The host tests below simulate the protocol and synthetic
colours. A real lab run must still establish that Android composites the two
protected layers as black before the image reader delivers the CPU frames.
This check covers only delivered frames. It cannot certify skipped frames,
GPU handles, physical displays or recording on the Mac.

```sh
python3 -B -m unittest discover -s Tests/Android -p test_vdm_redaction.py
```
