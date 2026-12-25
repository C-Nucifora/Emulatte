#!/bin/sh
# Select the userdebug guest with ANDROID_SERIAL before running.
set -eu
apk=${1:?usage: gate2.sh platform-signed.apk runtime-folder [--view or --gpu]}
runtime=${2:?missing engine runtime folder}
shift 2
pkg=org.local.emulatte.guest
role=android.app.role.COMPANION_DEVICE_NEARBY_DEVICE_STREAMING

test "$(adb shell getprop ro.build.type)" = userdebug
test "$(adb shell getenforce)" = Enforcing
test "$(adb shell am get-current-user)" = 0
adb shell pm path "$pkg" | grep '^package:'
bytes=$(wc -c < "$apk" | tr -d ' ')
adb shell -T pm install -r --allow-persistent -S "$bytes" < "$apk"
adb shell cmd role add-role-holder --user 0 "$role" "$pkg" 0
adb shell cmd role get-role-holders --user 0 "$role" | grep -Fx "$pkg"

has_association() {
    adb shell cmd companiondevice list 0 | grep -F "mPackageName='$pkg'" |
        grep -F "mDeviceProfile='$role'" | grep -q 'mSelfManaged=true'
}
if ! has_association; then
    # cp4a takes positional arguments. cmd_options is enabled only in trunk_staging.
    adb shell cmd companiondevice associate 0 "$pkg" 02:00:00:00:57:01 "$role" true
    # CDM stores the association asynchronously after RoleManager calls back.
    until has_association; do
        printf '%s\n' 'Waiting for CDM. Check adb logcat for CDM_AssociationRequestsProcessor.'
        sleep 1
    done
fi
printf '%s\n' 'Found self-managed nearby streaming association'
permissions=$(adb shell dumpsys package "$pkg")
for permission in REQUEST_COMPANION_SELF_MANAGED REQUEST_COMPANION_PROFILE_NEARBY_DEVICE_STREAMING \
    CREATE_VIRTUAL_DEVICE ADD_TRUSTED_DISPLAY CAPTURE_SECURE_VIDEO_OUTPUT; do
    printf '%s\n' "$permissions" | grep -F "android.permission.$permission: granted=true"
done
exec python3 -B "$(dirname "$0")/gate2.py" "$runtime" "$@"
