#!/system/bin/sh
# shellcheck shell=sh
# Run in one raw adb shell. Its stdin belongs to the lab process. EOF, disconnect
# or interruption must release the PIN even if the host cannot run another command.
set -eu

verify_empty() {
    [ "$(locksettings verify --user 0 </dev/null)" = 'Lock credential verified successfully' ]
}

cleanup() {
    trap - EXIT
    trap '' HUP INT TERM PIPE
    # A command can fail after committing its change. Verify the resulting state.
    locksettings clear --user 0 --old "$pin" </dev/null >/dev/null || true
    verify_empty || exit 1
    input keyevent KEYCODE_WAKEUP
    wm dismiss-keyguard
}

[ "$(am get-current-user </dev/null)" = 0 ] && verify_empty || exit 1
IFS= read -r pin
case "$pin" in ''|*[!0-9]*) exit 1 ;; esac
trap cleanup EXIT
trap 'exit 1' HUP INT TERM PIPE
locksettings set-pin --user 0 "$pin" </dev/null >/dev/null
[ "$(locksettings verify --user 0 --old "$pin" </dev/null)" = 'Lock credential verified successfully' ]
printf 'ready\n'
IFS= read -r _ || true
