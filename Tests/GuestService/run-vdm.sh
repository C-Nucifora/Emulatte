#!/bin/sh
set -eu
tests=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
guest=$tests/../../Android/GuestService
base=$guest/src/org/local/emulatte/guest
source=$guest/vdm/src/org/local/emulatte/guest/vdm
work=$(mktemp -d "${TMPDIR:-/tmp}/emulatte-vdm-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

javac --release 17 -encoding UTF-8 -Xlint:all -Werror -cp "$work" -d "$work" \
    "$source/Geometry.java" "$source/FrameLease.java" "$source/LaunchTokens.java" \
    "$source/TouchPhase.java" "$source/FrameConnections.java" \
    "$base/SharingState.java" "$base/RequestException.java" "$source/../VdmAccess.java" \
    "$tests/VdmAccessTest.java" "$source/Failure.java" \
    "$tests/VdmTest.java"
java -cp "$work" org.local.emulatte.guest.VdmAccessTest
java -cp "$work" org.local.emulatte.guest.vdm.VdmTest
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -fsyntax-only "$tests/VdmRowsTest.cpp"
echo 'pass: CPU row padding and split chunks'
