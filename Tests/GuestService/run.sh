#!/bin/sh
# Host tests for the guest service, including its wire format, argument checks,
# notification, follow and app management rules, folder limits, file export and the
# accessibility tree.
# Needs JDK 17 or newer on PATH.
set -eu

tests=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
guest=$tests/../../Android/GuestService
source=$guest/src/org/local/emulatte/guest

work=$(mktemp -d "${TMPDIR:-/tmp}/emulatte-guest-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

javac --release 17 -encoding UTF-8 -Xlint:all -cp "$work" -d "$work" \
    "$guest/LogReader/src/org/local/emulatte/logreader/LogRead.java" \
    "$guest/LogReader/src/org/local/emulatte/logreader/LogSlice.java" "$tests/LogSliceTest.java" \
    "$source/LogRequests.java" "$tests/LogRequestsTest.java" \
    "$source/Wire.java" "$source/Arguments.java" "$source/RequestException.java" \
    "$source/WindowRequest.java" "$source/GuestAccess.java" "$tests/GuestAccessTest.java" \
    "$source/NotificationMirror.java" "$source/GuestLimits.java" "$source/MacFolderUsage.java" \
    "$source/MacFolderOpens.java" "$source/MacFolderWaits.java" \
    "$source/ExportStream.java" "$source/HostStateRules.java" "$source/ManageRules.java" \
    "$source/SharingState.java" "$source/WifiRetry.java" "$tests/WifiRetryTest.java" \
    "$source/ListenerRetry.java" "$tests/ListenerRetryTest.java" \
    "$source/ClipboardFilter.java" "$source/ContentOfferPlan.java" "$source/ObbFiles.java" \
    "$source/ObbRestart.java" "$tests/ObbRestartTest.java" \
    "$source/TextInputTracker.java" "$source/TextInputRules.java" "$source/TextInputOrder.java" \
    "$source/A11yConsent.java" "$source/A11yActions.java" "$source/A11yAnnouncements.java" "$source/A11yIds.java" \
    "$source/A11yBudget.java" "$source/A11yJson.java" "$source/A11yNode.java" "$source/A11yOrder.java" \
    "$source/A11yRole.java" "$source/A11ySchedule.java" "$source/A11yServiceList.java" \
    "$source/A11yTree.java" "$source/A11yEditor.java" "$source/A11yRead.java" "$tests/A11yTreeTest.java" "$tests/A11yStreamTest.java" \
    "$tests/A11yCostTest.java" \
    "$source/StorageRoot.java" "$source/StorageWait.java" "$source/DownloadSpace.java" "$tests/DownloadSpaceTest.java" \
    "$source/DownloadTime.java" "$tests/DownloadTimeTest.java" \
    "$tests/WireTest.java" "$tests/ArgumentsTest.java" "$tests/NotificationMirrorTest.java" \
    "$tests/MacFolderUsageTest.java" "$tests/ExportStreamTest.java" \
    "$tests/ClipboardFilterTest.java" "$tests/ContentOfferPlanTest.java" \
    "$tests/HostStateRulesTest.java" "$tests/ManageRulesTest.java" "$tests/ObbFilesTest.java" \
    "$tests/TextInputTest.java" "$tests/TextInputOrderTest.java"
# Only the Android-facing tests use the small framework doubles in platform.
javac --release 17 -encoding UTF-8 -Xlint:all -cp "$work" -d "$work" \
    -sourcepath "$tests/platform" "$source/VsockServer.java" "$tests/VsockServerTest.java" \
    "$source/ExportPickerActivity.java" "$source/ExportGrantService.java" \
    "$tests/ExportPickerTest.java" \
    "$source/TextClipboard.java" "$tests/TextClipboardTest.java" \
    "$source/GuestLink.java" "$tests/GuestLinkTest.java" \
    "$source/LinkWire.java" "$tests/LinkWireTest.java" \
    "$source/TextInputService.java" "$source/TextInputSession.java" "$tests/TextInputServiceTest.java" \
    "$source/Displays.java" "$source/A11yBridge.java" "$source/A11yReader.java" \
    "$source/A11yWatch.java" "$source/A11yActor.java" "$tests/A11yPlatformTest.java" "$tests/A11yBudgetTest.java" \
    "$tests/A11yDeliveryTest.java" \
    "$tests/../Lab/src/main/java/org/local/emulatte/lab/VirtualIds.java" "$tests/ManyViewsTest.java" \
    "$tests/A11yQueuedReadTest.java" "$tests/A11yParallelTest.java" \
    "$source/MacFolderLoops.java" "$source/MacFolderProvider.java" \
    "$source/MacFolderSession.java" \
    "$tests/FakeMac.java" "$tests/MacFolderSaveTest.java" "$tests/MacFolderLoopTest.java"
java -cp "$work" org.local.emulatte.guest.LinkWireTest
java -cp "$work" org.local.emulatte.guest.VsockServerTest "$work"
java -cp "$work" org.local.emulatte.guest.TextClipboardTest "$work"
java -cp "$work" org.local.emulatte.guest.A11yPlatformTest
java -ea -cp "$work" org.local.emulatte.guest.ManyViewsTest
java -cp "$work" org.local.emulatte.guest.TextInputServiceTest
java -Xmx192m -cp "$work" org.local.emulatte.guest.A11yDeliveryTest
java -Xmx192m -cp "$work" org.local.emulatte.guest.A11yBudgetTest
java -Xmx192m -cp "$work" org.local.emulatte.guest.A11yParallelTest
java -Xmx192m -cp "$work" org.local.emulatte.guest.A11yQueuedReadTest
java -cp "$work" org.local.emulatte.guest.MacFolderSaveTest
# Android's heap size sets how many files may be open.
java -Xmx192m -cp "$work" org.local.emulatte.guest.MacFolderLoopTest
# Replace the watch tests' session double with the real session for the status test.
javac --release 17 -encoding UTF-8 -Xlint:all -cp "$work" -d "$work" \
    -sourcepath "$tests/platform" "$source/A11ySession.java" "$tests/A11yStatusTest.java"
java -cp "$work" org.local.emulatte.guest.A11yStatusTest
java -cp "$work" org.local.emulatte.logreader.LogSliceTest
java -cp "$work" org.local.emulatte.guest.LogRequestsTest
java -cp "$work" org.local.emulatte.guest.WireTest
java -cp "$work" org.local.emulatte.guest.GuestLinkTest "$tests/../Fixtures/links.tsv"
java -cp "$work" org.local.emulatte.guest.GuestAccessTest
java -cp "$work" org.local.emulatte.guest.WifiRetryTest
java -cp "$work" org.local.emulatte.guest.ListenerRetryTest
java -cp "$work" org.local.emulatte.guest.ArgumentsTest
java -cp "$work" org.local.emulatte.guest.NotificationMirrorTest
java -cp "$work" org.local.emulatte.guest.MacFolderUsageTest
java -cp "$work" org.local.emulatte.guest.DownloadSpaceTest "$work"
java -cp "$work" org.local.emulatte.guest.DownloadTimeTest "$work"
java -cp "$work" org.local.emulatte.guest.ExportStreamTest
java -cp "$work" org.local.emulatte.guest.ExportPickerTest
java -cp "$work" org.local.emulatte.guest.ClipboardFilterTest
java -cp "$work" org.local.emulatte.guest.ContentOfferPlanTest
java -cp "$work" org.local.emulatte.guest.HostStateRulesTest
java -cp "$work" org.local.emulatte.guest.ManageRulesTest
java -cp "$work" org.local.emulatte.guest.ObbFilesTest "$work"
java -cp "$work" org.local.emulatte.guest.ObbRestartTest "$work"
java -cp "$work" org.local.emulatte.guest.TextInputTest
java -cp "$work" org.local.emulatte.guest.TextInputOrderTest
java -cp "$work" org.local.emulatte.guest.A11yTreeTest
java -cp "$work" org.local.emulatte.guest.A11yStreamTest
# The service has a 192 MiB heap.
java -Xmx192m -cp "$work" org.local.emulatte.guest.A11yCostTest
