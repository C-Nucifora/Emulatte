#!/bin/sh
# Tests the guest service's wire format on the host. Needs JDK 17 or newer on PATH.
set -eu

tests=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
source=$tests/../../Android/GuestService/src/org/local/emulatte/guest

work=$(mktemp -d "${TMPDIR:-/tmp}/emulatte-guest-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

javac --release 17 -encoding UTF-8 -Xlint:all -cp "$work" -d "$work" \
    "$source/Wire.java" "$source/RequestException.java" "$tests/WireTest.java"
java -cp "$work" org.local.emulatte.guest.WireTest
