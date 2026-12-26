# Emulatte development APKs

Built from `@SHA@`. On the Mac, use adb and a disposable userdebug guest with
the matching development platform certificate. Start with the normal image
and a PIN already set. Set `SERIAL` to the guest's adb serial, `RUNTIME` to
its private runtime directory and `SOURCE` to the Emulatte checkout at the
commit above. Run from the extracted bundle.

```sh
set -e
shasum -a 256 -c SHA256SUMS
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" displays
adb -s "$SERIAL" install -t -g EmulatteLab.apk
adb -s "$SERIAL" install -r --allow-persistent EmulatteGuestService-lab.apk
adb -s "$SERIAL" reboot
```

Unlock Android with the PIN after reboot. Only the test app is granted
notification posting. From an unlocked home screen run the following command.
At the final prompt enter the PIN in Android System again. Never type it in
the terminal.

```sh
umask 077
python3 -B "$SOURCE/Tests/Acceptance/lab.py" --runtime "$RUNTIME" --adb "$SERIAL" \
  cases --allow-accessibility --allow-notifications > session.jsonl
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
