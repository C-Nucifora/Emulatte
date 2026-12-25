#!/bin/sh
# Prepare a userdebug guest for Gate 2, then run the driver.
# Select the guest with ANDROID_SERIAL before running.
set -eu
usage='usage: gate2.sh (--image | platform-signed.apk) runtime-folder [--script folder, --view or --gpu]'
apk=${1:?$usage}
runtime=${2:?$usage}
shift 2
driver=$(dirname "$0")/gate2.py
if test "$apk" = --image; then
    # The service handles association and the system prompt on display 0.
    exec python3 -B "$driver" "$runtime" "$@"
fi
pkg=org.local.emulatte.guest
role=android.app.role.COMPANION_DEVICE_NEARBY_DEVICE_STREAMING
# Longest wait for Android to store an association, in seconds.
patience=30

say() {
    printf '%s\n' "$*"
}

stop() {
    say "gate2.sh: $*" >&2
    exit 2
}

# Output of a guest command. adb can end lines with a carriage return. The pipe hides the
# exit status, so commands that must succeed call adb directly.
guest() {
    adb shell "$@" | tr -d '\r'
}

expect() {
    found=$(guest "$2")
    test "$found" = "$3" || stop "$1 is '$found'. Gate 2 needs '$3'."
    say "$1 is $found"
}

digest() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    else
        shasum -a 256 "$1"
    fi | cut -d ' ' -f 1
}

has_association() {
    guest cmd companiondevice list 0 | grep -F "mPackageName='$pkg'" |
        grep -F "mDeviceProfile='$role'" | grep -q 'mSelfManaged=true'
}

wait_for_association() {
    waited=0
    until has_association; do
        test "$waited" -lt "$patience" || return 1
        sleep 1
        waited=$((waited + 1))
    done
}

test -f "$apk" || stop "no APK at $apk"
test -S "$runtime/vsock.sock" || stop "no engine socket at $runtime/vsock.sock"
expect 'Build type' 'getprop ro.build.type' userdebug
expect 'SELinux' getenforce Enforcing
expect 'Current user' 'am get-current-user' 0
installed=$(guest pm path "$pkg" | sed -n 's/^package://p' | head -n 1)
test -n "$installed" || stop "$pkg is not installed. Gate 2 updates the system app in the image."

# Installing the same file again would only cost another reboot.
if test "$(guest sha256sum "$installed" | cut -d ' ' -f 1)" = "$(digest "$apk")"; then
    say "The update is already installed at $installed"
else
    bytes=$(wc -c < "$apk" | tr -d ' ')
    adb shell -T pm install -r --allow-persistent -S "$bytes" < "$apk" ||
        stop 'pm install failed. Check the signer and the version code.'
    # Killing the persistent process starts the system image copy again.
    say 'Rebooting Android to load the updated guest service.'
    adb reboot || stop 'Update installed but adb reboot failed. Reboot Android before continuing.'
    stop 'Update installed. Wait for Android, unlock display 0 and rerun this command with the new runtime folder.'
fi

adb shell cmd role add-role-holder --user 0 "$role" "$pkg" 0 ||
    stop "Android refused to add $pkg to $role"
guest cmd role get-role-holders --user 0 "$role" | tr ';' '\n' | grep -Fxq "$pkg" ||
    stop "$pkg does not hold $role"
say "$pkg holds the nearby streaming role"

if ! has_association; then
    # The command has two grammars, chosen by a build flag. The option form fails without
    # side effects where Android expects positions. The reverse would store a useless
    # association with no profile.
    tried=$(adb shell cmd companiondevice associate 0 "$pkg" \
        --profile "$role" --self-managed true 2>&1 || true)
    case $tried in
    *Exception* | *MAC* | *mac*)
        say 'This build takes positional arguments for associate'
        adb shell cmd companiondevice associate 0 "$pkg" 02:00:00:00:57:01 "$role" true ||
            stop 'Android refused the association'
        ;;
    esac
    # Android stores the association after the role manager calls back.
    wait_for_association || stop "no association after $patience seconds. Run:
  adb logcat -d -s CDM_AssociationRequestsProcessor"
fi
say 'Found the self-managed nearby streaming association'

# The grants are evidence only. A failed session names the missing permission itself.
state=$(guest dumpsys package "$pkg")
for permission in REQUEST_COMPANION_SELF_MANAGED REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING \
    CREATE_VIRTUAL_DEVICE ADD_TRUSTED_DISPLAY SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE; do
    if say "$state" | grep -Fq "android.permission.$permission: granted=true"; then
        say "granted $permission"
    else
        say "NOT REPORTED AS GRANTED $permission"
    fi
done

# Display 0 must be awake and past the keyguard, or the service refuses every stream.
guest input keyevent 224
guest wm dismiss-keyguard
# The IME row needs the soft keyboard to show beside the virtual hardware keyboard.
guest settings put secure show_ime_with_hard_keyboard 1

# A matching file on disk does not prove that the running process loaded it.
status=0
python3 -B "$driver" "$runtime" --probe || status=$?
case $status in
0) ;;
3) stop 'the old service is still running. Run: adb reboot
Wait for adb, unlock display 0, then run this script again with the new runtime folder.' ;;
*) exit "$status" ;;
esac

exec python3 -B "$driver" "$runtime" "$@"
