# Emulatte

Emulatte is an experimental player for Android apps on Apple silicon. It runs one ARM64 guest and gives each launched app a Mac window, a Dock icon and a place in Cmd-Tab.

**Development status.** The Mac app builds and can inspect packages offline. A Linux guest drove two native Mac windows alongside its system display. The Android 17 image still needs a complete build and boot test. There is no ready-to-run Android distribution, Google Play access or verified game benchmark.

## Try the Mac app

Use an Apple silicon Mac with macOS 15 or later, full Xcode and Swift 6. From the checkout, run

```sh
Tools/build-macos.sh
open build/Emulatte.app
```

Drop a trusted APK, APKS, APKM or XAPK into **Installer**. For loose splits, select the base and its matching APKs together. You can inspect the package ID, version, permissions, selected splits and compatibility warnings without starting a VM. Android checks signatures during installation. OBB transfer and 32-bit native code are unsupported.

The same inspector prints JSON from the command line.

```sh
build/Emulatte.app/Contents/MacOS/Emulatte --inspect /path/to/app.apk
```

## Run a development guest

1. [Build the engine and optional GPU renderer](Tools/Engine/README.md) on the Mac. They stay outside the app bundle.
2. [Build the Android image](Android/Image/README.md) on x86-64 Linux. The product includes [Emulatte Guest Service](Android/GuestService/README.md). AOSP recommends 400 GB of free disk space and at least 64 GB of RAM.
3. [Verify the images](Android/Image/verify-images.md), then follow the [first-run checks](Docs/FirstRun.md). Use disposable data until persistence, signing and shutdown have been tested on Android.

Each new instance starts from a private snapshot. Choose its data disk capacity at setup. The suggested 64 GiB disk grows as Android writes to it. Reopening the same image set keeps its existing disk.

The player reserves one display for Android System and supports up to 15 app displays. Click inside the destination window after Cmd-Tab to direct typing there. Game controls map keys to touch points. Copying text between clipboards is manual unless you turn on plain text sync. You can also share one folder for the session, a location or the microphone, and opt in to mirroring public notification text.

## Run the tests

On the Mac, run the Swift tests with warnings treated as errors.

```sh
swift test -Xswiftc -warnings-as-errors
```

On Linux or macOS, run the image verifier tests with Bash and Python 3.8 or later. On Linux the same command also checks the build host preflight script. The guest transfer tests require JDK 17 or later.

```sh
python3 -B -m unittest discover -s Tests/Android
Tests/GuestService/run.sh
```

These tests use generated data. The [acceptance walkthrough](Docs/FirstRun.md) covers installation, launch, input, sharing and performance on a running Android guest.

## Source and distribution

Emulatte's original code uses the [Apache 2.0 licence](LICENSE). Read the [notices](NOTICE), [package inspector attribution](ThirdParty/AvoPackages/README.md) and [engine attribution](ThirdParty/AvoEngine/README.md) for reused components and changes. Builds use ad hoc signatures for local development. Distribution requires a separate review of signing, guest images, licences and source obligations.

Android is a trademark of Google LLC.
