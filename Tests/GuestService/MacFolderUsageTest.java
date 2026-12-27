package org.local.emulatte.guest;

/** Host-JVM regression tests for MacFolderUsage. Run them with run.sh. */
final class MacFolderUsageTest {
    private static final int APP = 10_001;
    private static final int OTHER = 10_002;

    public static void main(String[] args) {
        budget();
        twoApps();
        reconnect();

        MacFolderUsage usage = new MacFolderUsage();
        check(usage.opened("a") && usage.isOpen("a"), "a file opens");
        check(!usage.opened("a"), "a reused handle is noticed");
        usage.closed("a");
        check(!usage.isOpen("a") && usage.opened("a"), "a closed handle can come back");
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

    private static void budget() {
        equal(192, GuestLimits.folderHandles(192 << 20));
        equal(512, GuestLimits.folderHandles(512 << 20));
        // One more file needs a whole buffer in the eighth.
        equal(191, GuestLimits.folderHandles((192 << 20) - 1));
        equal(192, GuestLimits.folderHandles((193 << 20) - 1));
        equal(193, GuestLimits.folderHandles(193 << 20));
        equal(0, GuestLimits.folderHandles(1 << 19));
        // A runtime without a limit reports this.
        equal(Integer.MAX_VALUE, GuestLimits.folderHandles(Long.MAX_VALUE));
        equal(GuestLimits.folderHandles(Runtime.getRuntime().maxMemory()),
                GuestLimits.FOLDER_HANDLES);
    }

    private static void twoApps() {
        MacFolderOpens opens = new MacFolderOpens(192);
        equal(96, open(opens, APP));
        equal(96, open(opens, OTHER));
        check(!opens.reserve(APP + 2), "a third app waits at the total");
        opens.release(OTHER);
        check(!opens.reserve(APP), "room from another app does not lift the app limit");
        check(opens.reserve(APP + 2), "closing a file makes room for a third app");
        check(!opens.reserve(OTHER), "and the total holds");
        // An odd total rounds the share of one app down.
        equal(2, open(new MacFolderOpens(5), APP));
    }

    private static void reconnect() {
        MacFolderOpens opens = new MacFolderOpens(4);
        MacFolderUsage share = new MacFolderUsage();
        equal(2, open(opens, APP));
        check(share.opened("a") && share.opened("b"), "the first share has two files");
        // The Mac disconnects. The app still holds both proxies when a new share starts.
        share = new MacFolderUsage();
        check(!share.isOpen("a") && share.opened("a"), "a new share has its own handles");
        check(!opens.reserve(APP), "files from the last share still count");
        check(opens.reserve(OTHER), "another app has its own part");
        opens.release(APP);
        equal(1, open(opens, APP));
    }

    private static int open(MacFolderOpens opens, int uid) {
        int count = 0;
        while (opens.reserve(uid)) {
            check(++count <= 1_000, "one app can open files without end");
        }
        return count;
    }

    private static void equal(int expected, int actual) {
        check(expected == actual, "expected " + expected + ", got " + actual);
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }
}
