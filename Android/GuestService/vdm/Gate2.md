# Gate 2 on Android 17 userdebug

Use a disposable Cuttlefish phone VM with the original platform-signed privileged guest service installed, SELinux enforcing, user 0 unlocked and adb connected to that guest. The [development repack](../../Image/remix/README.md) is suitable. Keep its public test keys and adb off untrusted networks. A fresh sideload on stock Android will lack the domain, system identity and role eligibility.

## Build the update on Linux

From the repository root, put JDK 21, Build Tools 37.0.0 and the NDK r28c LLVM bin directory on PATH. Install the public API 37 SDK. Use a private working directory outside the checkout. If a full Android source checkout is available, point GFXSTREAM and SYSTEM_CORE at its hardware/google/gfxstream and system/core instead of fetching the headers.

```bash
work=$(mktemp -d)
export GFXSTREAM="$work/hardware/google/gfxstream" SYSTEM_CORE="$work/system/core"
for project in hardware/google/gfxstream system/core; do
    git init -q "$work/$project"
    git -C "$work/$project" fetch --depth=1 --filter=blob:none \
        "https://android.googlesource.com/platform/$project" refs/tags/android-17.0.0_r2
done
git -C "$GFXSTREAM" checkout FETCH_HEAD -- guest/gralloc_cb/include
git -C "$SYSTEM_CORE" checkout FETCH_HEAD -- libcutils/include/cutils/native_handle.h
curl -fsSL https://repo.maven.apache.org/maven2/org/robolectric/android-all/17-robolectric-16653203/android-all-17-robolectric-16653203.jar -o "$work/platform.jar"
curl -fsSL https://dl.google.com/dl/android/maven2/androidx/annotation/annotation/1.5.0/annotation-1.5.0.jar -o "$work/annotations.jar"
curl -fsSL https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/kotlin-stdlib/1.9.24/kotlin-stdlib-1.9.24.jar -o "$work/kotlin.jar"
export PLATFORM_CP="$work/platform.jar:$work/annotations.jar:$work/kotlin.jar"
export ANDROID_JAR="$ANDROID_HOME/platforms/android-37/android.jar"
Android/GuestService/vdm/build-apk.sh "$work/unsigned.apk"
```

The two header projects resolve to `84e9068946c804d3424dd0ddb4e1e211f7c19183` and `f27a8b52f9bf2b6c185c244ea0d7373df6ecfd8a` respectively. No vendor library is required. The annotation jars satisfy platform class-file annotations during javac's full lint check. D8 uses minimum API 36 because this compiler warns on 37. The APK minimum, target and version code are all 37. JNI targets arm64 API 35 with 16 KiB page alignment.

Sign with the same development platform key as the installed system app. Set `keys` to the AOSP development key directory containing platform.pk8 and platform.x509.pem. For a development repack, the matching public test files are cached as Base64 under its work/cache/keys. Decode those copies only for that disposable build.

```bash
apk="$work/EmulatteGuestService.apk"
apksigner sign --key "$keys/platform.pk8" --cert "$keys/platform.x509.pem" \
    --v4-signing-enabled false --out "$apk" "$work/unsigned.apk"
apksigner verify --print-certs "$apk"
zipalign -c -P 16 4 "$apk"
aapt2 dump badging "$apk"
```

Expect the development certificate SHA-256 beginning `c8a2e9bc`, successful alignment and package `org.local.emulatte.guest` with the five [VDM permissions](README.md). Copy the signed APK to the machine running the engine. Keep signing keys off that machine.

## Run without the overlay

1. Boot the guest and run `adb devices`. Export ANDROID_SERIAL for the intended guest. Expect `device`. Check `adb shell getprop ro.build.type`, `adb shell getenforce`, and `adb shell am get-current-user`. Expect `userdebug`, `Enforcing`, and `0`. Unlock display 0. Use the Mac's Android Runtime socket folder as RUNTIME.
2. Install Markor and Cromite on user 0. Check `adb shell pm path net.gsantner.markor` and `adb shell pm path org.cromite.cromite`. Each should return at least one package path. Complete first-run prompts and make Cromite the default browser. Close any existing physical app windows. Disable automatic pause during this test.
3. Use Python 3 with Tk on the engine machine for live, clickable CPU previews. The driver uses the engine socket for display and input. adb alone cannot impersonate the trusted vsock host CID.

```sh
Android/GuestService/vdm/gate2.sh "$apk" "$RUNTIME" --view
```

The [setup script](gate2.sh) checks the preconditions, installs the update and runs the following commands. These lines document the script. Do not repeat the associate command if a matching self-managed association already exists.

```sh
pkg=org.local.emulatte.guest
role=android.app.role.COMPANION_DEVICE_NEARBY_DEVICE_STREAMING
bytes=$(wc -c < "$apk" | tr -d ' ')
adb shell -T pm install -r --allow-persistent -S "$bytes" < "$apk"
adb shell cmd role add-role-holder --user 0 "$role" "$pkg" 0
adb shell cmd role get-role-holders --user 0 "$role"
adb shell cmd companiondevice associate 0 "$pkg" 02:00:00:00:57:01 "$role" true
adb shell cmd companiondevice list 0
adb shell dumpsys package "$pkg"
python3 -B Android/GuestService/vdm/gate2.py "$RUNTIME" --view
```

Expect install `Success`, the package as role holder, an association with `mSelfManaged=true` and the nearby profile, then `granted=true` for both companion requests, CREATE_VIRTUAL_DEVICE, ADD_TRUSTED_DISPLAY and CAPTURE_SECURE_VIDEO_OUTPUT. The role grants device creation. The platform signature supplies the signature permissions. These are not runtime permissions for `pm grant`. The positional shell grammar in cp4a needs a dummy locally administered MAC even for self-managed devices. The help text shows the newer grammar. Only on a build with cmd_options enabled use `adb shell cmd companiondevice associate 0 "$pkg" --profile "$role" --self-managed true`.

If Android still serves the old persistent process, reboot the test guest with `adb reboot`, wait for adb, unlock and rerun the Python client with the new socket folder. If role or grant checks fail, inspect the signer and system package flags before continuing. A non-debuggable image needs the integrated APK and grants. Do not disable SELinux.

## Observe and interact

| Check | Expected result |
| --- | --- |
| Connect and launch | A control `ready` names one association and device. Open replies for logical windows 17 and 42 name different Android displays. Each frame connection prints `ready` and its first FRAME. Each launch produces a `top` for Markor or Cromite. |
| Confirm routing | `adb shell dumpsys display` and `adb shell dumpsys input` show two Emulatte displays and separate touch and key devices. Click an editor in each preview. Alternate between windows and type different letters. Only the selected editor changes. |
| IME | F2 requests local IME, F3 hides it. With the guest configured to show the soft keyboard alongside hardware keys, focus an editor. The keyboard should appear on that display, then disappear. |
| Back | Press Escape in Cromite until its last activity finishes. Expect `empty`, a close reply for 42 and frame EOF. Some launchers only background their task on Back. Record that separately. |
| Cross-app launch | In Markor open a note containing `https://example.org/` in preview and click the link. Expect `blocked` for Cromite with a ticket, an open for 43, a replay reply and a new Cromite `top`. Markor remains in 17. A chooser or reused task is a different result. |
| Result-bearing picker | Open Markor's system document picker. Choose a harmless test document. Expect DocumentsUI in 17 and a return to Markor with the selection. A `blocked` without a ticket cannot be replayed. |
| Lock and disconnect | Lock Android or select End session. Expect control EOF and no remaining Emulatte virtual displays. After unlock, rerun the client. Expect a new session using the original association. |
| Policy | Run `adb logcat -b all -d \| grep -E 'EmulatteVDM\|VirtualDevice\|CDM_\|avc: denied'` and `adb shell ls -Z /dev/dri/renderD128`. Expect no relevant denials and a gpu_device label. Keep failures with the build and renderer details. |

Omit `--view` to print events and drain CPU frames without Tk. After ending the first session, run `python3 -B Android/GuestService/vdm/gate2.py "$RUNTIME" --gpu` under gfxstream. Expect nonzero resource IDs and zero payload bytes. The driver releases those frames without reading a ColorBuffer. Only an engine copy and visual check can prove GPU handle identity. A successful Gate 2 requires the interaction checks under enforcing SELinux.

For a separate consent test, use a clean VDM-enabled system image without the shell-created association. Run the Python client directly and watch display 0 for `pending`. Record whether confirmation appears. The overlay alone may still require consent.

## Host checks

```sh
sh Tests/GuestService/run.sh
CXX=clang++ sh Tests/GuestService/run-vdm.sh
python3 -B -m unittest discover -s Tests/Android
```

These require JDK 17 or later, a C++17 compiler and Python 3. They cover the original guest logic, padded pixel rows, coordinates, lease retirement, replay tickets, manifest grants and the driver against a simulated socket. They do not exercise Android, graphics hardware or the interactive Tk previews.
