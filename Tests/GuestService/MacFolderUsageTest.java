package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;

/** Host-JVM regression tests for the shared folder limits. Run them with run.sh. */
final class MacFolderUsageTest {
    private static final int APP = 10_001;
    private static final int OTHER = 10_002;

    public static void main(String[] args) {
        budget();
        twoApps();
        failedOpens();
        reconnect();

        MacFolderUsage usage = new MacFolderUsage();
        check(usage.opened("a", "file") && usage.isOpen("a"), "a file opens");
        check(!usage.opened("a", "other"), "a reused handle is noticed");
        usage.closed("a");
        check(!usage.isOpen("a") && usage.opened("a", "file"), "a closed handle can come back");
        check(!usage.isReplacing("a"), "an ordinary writer replaces nothing");
        usage.emptied("a");
        check(usage.opened("b", "file") && usage.opened("c", "other"), "more handles");
        usage.emptied("c");
        check(usage.isReplacing("a") && !usage.isReplacing("b") && usage.isReplacing("c"),
                "each file has its own");
        usage.emptied("b");
        check(!usage.isReplacing("a") && usage.isReplacing("b"), "the last one to empty it counts");
        usage.closed("a");
        check(usage.isReplacing("b"), "closing another handle changes nothing");
        for (int i = 0; i < GuestLimits.FOLDER_CREATES_PER_APP; i++) {
            usage.created(APP);
        }
        check(!usage.mayCreate(APP) && usage.mayCreate(OTHER), "created files are limited per app");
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
        List<MacFolderOpens.Room> own = open(opens, APP);
        equal(96, own.size());
        List<MacFolderOpens.Room> other = open(opens, OTHER);
        equal(96, other.size());
        check(opens.reserve(APP + 2) == null, "a third app waits at the total");
        other.get(0).release();
        check(opens.reserve(APP) == null, "room from another app does not lift the app limit");
        check(opens.reserve(APP + 2) != null, "closing a file makes room for a third app");
        check(opens.reserve(OTHER) == null, "and the total holds");
        // An odd total rounds the share of one app down.
        equal(2, open(new MacFolderOpens(5), APP).size());
    }

    private static void failedOpens() {
        MacFolderOpens opens = new MacFolderOpens(4);
        for (int i = 0; i < 10; i++) {
            try (MacFolderOpens.Room room = opens.reserve(APP)) {
                check(room != null, "a failed open gives its room back");
                throw new IllegalStateException();
            } catch (IllegalStateException expected) {
                // The Mac refused, or the caller cancelled.
            }
        }
        // The proxy can fail after the file took the room. Android can then release it too.
        MacFolderOpens.Room first;
        try (MacFolderOpens.Room room = opens.reserve(APP)) {
            first = room.keep();
        }
        MacFolderOpens.Room second = opens.reserve(APP);
        check(second != null && opens.reserve(APP) == null, "an open file keeps its room");
        first.release();
        first.release();
        first.close();
        check(opens.reserve(APP) != null, "a release makes room");
        check(opens.reserve(APP) == null, "a second release makes no more");
        second.release();
        first.release();
        equal(1, open(opens, APP).size());
    }

    private static void reconnect() {
        MacFolderOpens opens = new MacFolderOpens(4);
        MacFolderUsage share = new MacFolderUsage();
        List<MacFolderOpens.Room> old = open(opens, APP);
        check(share.opened("a", "a") && share.opened("b", "b"), "the first share has two files");
        // The Mac disconnects. The app still holds both proxies when a new share starts.
        share = new MacFolderUsage();
        check(!share.isOpen("a") && share.opened("a", "a"), "a new share has its own handles");
        check(opens.reserve(APP) == null, "files from the last share still count");
        check(opens.reserve(OTHER) != null, "another app has its own part");
        old.get(0).release();
        old.get(0).release();
        equal(1, open(opens, APP).size());
    }

    private static List<MacFolderOpens.Room> open(MacFolderOpens opens, int uid) {
        List<MacFolderOpens.Room> rooms = new ArrayList<>();
        for (MacFolderOpens.Room room; (room = opens.reserve(uid)) != null;) {
            rooms.add(room.keep());
            check(rooms.size() <= 1_000, "one app can open files without end");
        }
        return rooms;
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
