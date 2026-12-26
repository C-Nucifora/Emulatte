package org.local.emulatte.guest;

import android.os.Binder;
import android.os.CancellationSignal;
import android.os.ProxyFileDescriptorCallback;
import android.os.storage.StorageManager;
import android.util.Log;

import java.io.FileNotFoundException;
import java.util.ArrayList;
import java.util.List;

/** Opens files through the real provider and counts what stays reserved. */
final class MacFolderProviderTest {
    private static final int APP = 10_001;
    private static final int OTHER = 10_002;

    private static final MacFolderProvider PROVIDER = new MacFolderProvider();
    private static final StorageManager STORAGE = PROVIDER.context.storage;

    public static void main(String[] args) throws Exception {
        MacFolderSession session = MacFolderSession.current = new MacFolderSession();
        check(room(APP) > 1 && room(APP) == GuestLimits.FOLDER_HANDLES / 2, "one app gets half");

        // Android releases a closed file from its handler.
        opened("r");
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 1, "an open file takes room");
        ProxyFileDescriptorCallback first = STORAGE.files.remove(0);
        first.onRelease();
        free(session, "closing a file gives its room back");
        first.onRelease();
        free(session, "a second release changes nothing");

        session.refuses = true;
        refused("r", null, "the Mac refuses");
        session.refuses = false;
        free(session, "a refused open keeps no room");
        STORAGE.fails = true;
        refused("w", null, "the proxy fails");
        STORAGE.fails = false;
        free(session, "a failed proxy keeps no room");
        CancellationSignal signal = new CancellationSignal();
        STORAGE.onOpen = () -> signal.cancelled = true;
        refused("w", signal, "the app cancels");
        STORAGE.onOpen = () -> {};
        free(session, "a cancelled open keeps no room");
        STORAGE.files.remove(0).onRelease();
        free(session, "its late release changes nothing");

        limit(session);
        loops(session);

        // The Mac disconnects and shares again while an app still holds a file.
        opened("rw");
        MacFolderSession next = MacFolderSession.current = new MacFolderSession();
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 1, "a file outlives its share");
        STORAGE.files.remove(0).onRelease();
        free(next, "its release still counts");
        refusedCall();
        System.out.println("ok   Mac folder files: every end of an open file gives its room back");
    }

    private static void limit(MacFolderSession session) throws Exception {
        int half = GuestLimits.FOLDER_HANDLES / 2;
        for (int i = 0; i < half; i++) {
            opened("r");
        }
        refused("r", null, "one app is at its limit");
        check(session.handles.size() == half, "the Mac is not asked past the limit");
        Binder.uid = OTHER;
        opened("r");
        Binder.uid = APP;
        for (ProxyFileDescriptorCallback file : List.copyOf(STORAGE.files)) {
            file.onRelease();
        }
        STORAGE.files.clear();
        free(session, "all files are closed");
    }

    /** Android's loop can end with files open. It then never releases them. */
    private static void loops(MacFolderSession session) throws Exception {
        opened("r");
        opened("rw");
        ProxyFileDescriptorCallback closed = STORAGE.files.remove(0);
        closed.onRelease();
        STORAGE.endLoop();
        free(session, "the end of a loop releases what it left open");
        closed.onRelease();
        STORAGE.files.remove(0).onRelease();
        free(session, "a late release changes nothing");

        // The next open starts another loop, and only its own end releases its files.
        opened("r");
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 1, "a new loop has its own files");
        STORAGE.files.remove(0).onRelease();
        STORAGE.endLoop();
        free(session, "a loop ends normally after its last file");

        STORAGE.onOpen = STORAGE::endLoop;
        refused("r", null, "the loop ends while a file opens");
        STORAGE.onOpen = () -> {};
        STORAGE.files.clear();
        free(session, "that file keeps no room");
    }

    /** Without the hidden call, files open and count as they did before it. */
    private static void refusedCall() throws Exception {
        MacFolderSession session = MacFolderSession.current = new MacFolderSession();
        // A normal end, so that the next file needs another loop.
        STORAGE.endLoop();
        STORAGE.hiddenCallMissing = true;
        Log.expected = true;
        int calls = STORAGE.hiddenCalls;
        for (String mode : List.of("r", "w", "rw")) {
            opened(mode);
        }
        check(STORAGE.files.size() == 3 && session.handles.size() == 3, "files still open");
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 3, "they still count");
        check(STORAGE.hiddenCalls == calls + 1, "Android is asked once");
        check(Log.warnings.size() == 1 && Log.warnings.get(0).contains("NoSuchMethodError"),
                "one line in the log: " + Log.warnings);
        for (ProxyFileDescriptorCallback file : List.copyOf(STORAGE.files)) {
            file.onRelease();
        }
        STORAGE.files.clear();
        free(session, "closing them gives the room back");
        STORAGE.fails = true;
        refused("r", null, "the public call fails");
        STORAGE.fails = false;
        free(session, "a failed public call keeps no room");
        limit(session);
    }

    private static void opened(String mode) throws Exception {
        PROVIDER.openDocument("file", mode, null);
    }

    private static void refused(String mode, CancellationSignal signal, String what) {
        try {
            PROVIDER.openDocument("file", mode, signal);
        } catch (FileNotFoundException | IllegalStateException expected) {
            return;
        }
        throw new AssertionError("opened a file although " + what);
    }

    private static void free(MacFolderSession session, String what) {
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 && session.handles.isEmpty(), what
                + ": room for " + room(APP) + ", Mac holds " + session.handles);
    }

    /** How many more files this app could open now. */
    private static int room(int uid) {
        Binder.uid = uid;
        List<MacFolderOpens.Room> rooms = new ArrayList<>();
        for (int i = 0; i <= GuestLimits.FOLDER_HANDLES; i++) {
            MacFolderOpens.Room room = MacFolderOpens.SHARED.reserve(uid);
            if (room == null) {
                break;
            }
            rooms.add(room);
        }
        rooms.forEach(MacFolderOpens.Room::close);
        return rooms.size();
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }
}
