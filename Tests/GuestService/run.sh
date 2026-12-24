#!/bin/sh
# Tests the parts of the guest service that need no Android classes: wire format, argument checks,
# notification, follow and app management rules, folder limits and file export.
# Needs JDK 17 or newer on PATH.
set -eu

tests=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
source=$tests/../../Android/GuestService/src/org/local/emulatte/guest

work=$(mktemp -d "${TMPDIR:-/tmp}/emulatte-guest-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

javac --release 17 -encoding UTF-8 -Xlint:all -cp "$work" -d "$work" \
    "$source/Wire.java" "$source/Arguments.java" "$source/RequestException.java" \
    "$source/NotificationMirror.java" "$source/GuestLimits.java" "$source/MacFolderUsage.java" \
    "$source/ExportStream.java" "$source/HostStateRules.java" "$source/ManageRules.java" \
    "$source/SharingState.java" \
    "$source/ClipboardFilter.java" "$source/ContentOfferPlan.java" "$source/ObbFiles.java" \
    "$source/TextInputTracker.java" "$source/TextInputRules.java" \
    "$tests/WireTest.java" "$tests/ArgumentsTest.java" "$tests/NotificationMirrorTest.java" \
    "$tests/MacFolderUsageTest.java" "$tests/ExportStreamTest.java" \
    "$tests/ClipboardFilterTest.java" "$tests/ContentOfferPlanTest.java" \
    "$tests/HostStateRulesTest.java" "$tests/ManageRulesTest.java" "$tests/ObbFilesTest.java" \
    "$tests/TextInputTest.java"
java -cp "$work" org.local.emulatte.guest.WireTest
java -cp "$work" org.local.emulatte.guest.ArgumentsTest
java -cp "$work" org.local.emulatte.guest.NotificationMirrorTest
java -cp "$work" org.local.emulatte.guest.MacFolderUsageTest
java -cp "$work" org.local.emulatte.guest.ExportStreamTest
java -cp "$work" org.local.emulatte.guest.ClipboardFilterTest
java -cp "$work" org.local.emulatte.guest.ContentOfferPlanTest
java -cp "$work" org.local.emulatte.guest.HostStateRulesTest
java -cp "$work" org.local.emulatte.guest.ManageRulesTest
java -cp "$work" org.local.emulatte.guest.ObbFilesTest "$work"
java -cp "$work" org.local.emulatte.guest.TextInputTest
