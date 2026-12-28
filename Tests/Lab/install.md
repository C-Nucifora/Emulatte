# Emulatte development APKs

For the standalone [AppSearch check](https://github.com/C-Nucifora/Emulatte/blob/@SHA@/Tests/Lab/README.md#check-appsearch),
install only `EmulatteSearch.apk` through Emulatte's Installer on a fresh
test instance. It needs no permissions. Skip the adb setup below.

Built from `@SHA@`. On the Mac, use adb and a disposable userdebug guest with
the matching development platform certificate. Start with the normal image
and no lock credential for user 0. Leave the Mac app and assistive features off.
Set `SERIAL` to the guest's adb serial, `RUNTIME` to
its private runtime directory and `SOURCE` to the Emulatte checkout at the
commit above. Run from the extracted bundle. The signed lab guest carries this
revision's bounded password store with counters and timing instrumentation.
Preview without contacting a device.

```sh
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --adb "$SERIAL" cases --dry-run
```

Install on a fresh disposable developer guest with automatic pause off.

```sh
set -e
shasum -a 256 -c SHA256SUMS
test "$(env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy -u ALL_PROXY -u all_proxy git -C "$SOURCE" rev-parse HEAD)" = "$(cat source-commit.txt)"
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" displays
test "$(adb -s "$SERIAL" shell am get-current-user)" = 0
test "$(adb -s "$SERIAL" shell locksettings verify --user 0)" = "Lock credential verified successfully"
adb -s "$SERIAL" install -t -g EmulatteLab.apk
adb -s "$SERIAL" install -r --allow-persistent EmulatteGuestService-lab.apk
adb -s "$SERIAL" reboot
adb -s "$SERIAL" wait-for-device
until [ "$(adb -s "$SERIAL" shell getprop sys.boot_completed)" = 1 ]; do sleep 1; done
```

All seven cases run headlessly. These flags allow guest accessibility and
temporary notification access and a temporary PIN. The last case clears the
PIN before checking resumed sharing. It does not test entering a PIN.

```sh
umask 077
LAB_DIR=$(mktemp -d)
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases --allow-accessibility --allow-notifications --allow-temporary-pin > "$LAB_DIR/session.jsonl"
```

See Tests/Lab/README.md for prerequisites and report fields.
Discard the instance afterwards. Use a new disposable guest for another
build because test APKs can have different signing keys.

Other tests can install their APKs separately on matching development
instances. The virtual display guest replaces the instrumented guest.
It needs the separate VDM image. Never install either guest on a release.

```sh
adb -s "$SERIAL" install EmulatteProbe.apk
adb -s "$SERIAL" install VdmRedaction.apk
# VDM image only
adb -s "$SERIAL" install -r --allow-persistent EmulatteGuestService-vdm.apk
adb -s "$SERIAL" reboot
```

For **frame pacing only**, skip the seven-case setup. Use the normal
development guest with adb already connected. From this bundle run the
following on a fresh instance. The runner resets the game override and
uninstalls both test apps and their data, including on failure. Reinstall
both before repeating. See Tests/Lab/README.md for manual cleanup after
a killed process, the measurements and the disk budget.

```sh
python3 -B "$SOURCE/Tests/Lab/pacing.py" --dry-run
shasum -a 256 -c SHA256SUMS
adb -s "$SERIAL" install -t EmulatteLab.apk
adb -s "$SERIAL" install -t EmulattePacingGame.apk
umask 077
python3 -B "$SOURCE/Tests/Lab/pacing.py" --runtime "$RUNTIME" --adb "$SERIAL" > pacing.jsonl
```
