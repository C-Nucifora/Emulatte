package org.local.emulatte.guest;

/** Host-JVM regression tests for MacFolderUsage. Run them with run.sh. */
final class MacFolderUsageTest {
    private static final int APP = 10_001;
    private static final int OTHER = 10_002;

    public static void main(String[] args) {
        MacFolderUsage usage = new MacFolderUsage();
        for (int i = 0; i < GuestLimits.FOLDER_HANDLES_PER_APP; i++) {
            check(usage.mayOpen(APP) && usage.opened("app-" + i, APP), "files under the app limit");
        }
        check(!usage.mayOpen(APP), "one app is stopped at its limit");
        check(usage.mayOpen(OTHER), "another app can still open files");
        check(!usage.opened("app-0", OTHER), "a reused handle is noticed");
        usage.closed("app-0");
        check(!usage.isOpen("app-0") && usage.mayOpen(APP), "closing a file makes room");

        for (int i = 0; usage.mayOpen(OTHER + i); i++) {
            usage.opened("other-" + i, OTHER + i);
        }
        check(!usage.mayOpen(1), "the total is limited too");

        for (int i = 0; i < GuestLimits.FOLDER_CREATES_PER_APP; i++) {
            usage.created(APP);
        }
        check(!usage.mayCreate(APP) && usage.mayCreate(OTHER), "created files are limited per app");

        MacFolderWaits waits = new MacFolderWaits();
        for (int i = 0; i < GuestLimits.FOLDER_SAVE_WAITS_PER_APP; i++) {
            check(waits.start(APP), "waits under the app limit");
        }
        check(!waits.start(APP), "one app is stopped at its share of the waits");
        int total = GuestLimits.FOLDER_SAVE_WAITS_PER_APP;
        for (int i = 0; waits.start(OTHER + i); i++) {
            total++;
        }
        check(total == GuestLimits.FOLDER_SAVE_WAITS, "the total of waits is limited too");
        waits.end(APP);
        check(waits.start(APP) && !waits.start(APP), "one end makes room for one wait");
        System.out.println("ok   Mac folder limits");
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }
}
