package org.local.emulatte.guest;

import android.os.Binder;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.Looper;
import android.os.ProxyFileDescriptorCallback;
import android.os.storage.StorageManager;
import android.system.ErrnoException;
import android.util.Log;

import java.io.FileNotFoundException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/** Opens files through the real provider and counts what stays reserved. */
final class MacFolderProviderTest {
    private static final int APP = 10_001;
    private static final int OTHER = 10_002;
    private static final String ORIGINAL = "original contents";

    private static MacFolderProvider PROVIDER = new MacFolderProvider();
    private static StorageManager STORAGE = PROVIDER.context.storage;

    public static void main(String[] args) throws Exception {
        FakeMac mac = new FakeMac(PROVIDER.context, ORIGINAL);
        check(room(APP) > 1 && room(APP) == GuestLimits.FOLDER_HANDLES / 2, "one app gets half");

        // Android releases a closed file from its handler.
        opened("r");
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 1, "an open file takes room");
        ProxyFileDescriptorCallback first = STORAGE.files.remove(0);
        first.onRelease();
        free(mac, "closing a file gives its room back");
        first.onRelease();
        free(mac, "a second release changes nothing");

        mac.refuses = true;
        refused("r", null, "the Mac refuses");
        mac.refuses = false;
        free(mac, "a refused open keeps no room");
        STORAGE.fails = true;
        refused("w", null, "the proxy fails");
        STORAGE.fails = false;
        free(mac, "a failed proxy keeps no room");
        CancellationSignal signal = new CancellationSignal();
        STORAGE.onOpen = () -> signal.cancelled = true;
        refused("w", signal, "the app cancels");
        STORAGE.onOpen = () -> {};
        free(mac, "a cancelled open keeps no room");
        STORAGE.files.remove(0).onRelease();
        free(mac, "its late release changes nothing");

        limit(mac);
        loops(mac);
        cutDuringAWrite(mac);
        savedBeforeTheLoopEnds(mac);
        anotherWriter(mac);

        // The Mac disconnects and shares again while an app still holds a file.
        opened("rw");
        mac.disconnect();
        FakeMac next = new FakeMac(PROVIDER.context, ORIGINAL);
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 1, "a file outlives its share");
        STORAGE.files.remove(0).onRelease();
        free(next, "its release still counts");
        next.disconnect();
        refusedCall(new NoSuchMethodError("openProxyFileDescriptor"), null);
        refusedCall(new IllegalAccessError("openProxyFileDescriptor"), null);
        refusedCall(null, new SecurityException("openProxyFileDescriptor"));
        System.out.println("ok   Mac folder files: every end of an open file gives its room back");
        System.out.println("ok   Mac folder files: a broken loop never saves half a file");
    }

    private static void limit(FakeMac mac) throws Exception {
        int half = GuestLimits.FOLDER_HANDLES / 2;
        for (int i = 0; i < half; i++) {
            opened("r");
        }
        refused("r", null, "one app is at its limit");
        check(mac.handles().size() == half, "the Mac is not asked past the limit");
        Binder.uid = OTHER;
        opened("r");
        Binder.uid = APP;
        for (ProxyFileDescriptorCallback file : List.copyOf(STORAGE.files)) {
            file.onRelease();
        }
        STORAGE.files.clear();
        free(mac, "all files are closed");
    }

    /** Android's loop can end with files open. It then never releases them. */
    private static void loops(FakeMac mac) throws Exception {
        opened("r");
        opened("rw");
        ProxyFileDescriptorCallback closed = STORAGE.files.remove(0);
        closed.onRelease();
        endLoop();
        free(mac, "the end of a loop releases what it left open");
        closed.onRelease();
        STORAGE.files.remove(0).onRelease();
        free(mac, "a late release changes nothing");

        // The next open starts another loop, and only its own end releases its files.
        opened("r");
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 1, "a new loop has its own files");
        STORAGE.files.remove(0).onRelease();
        endLoop();
        free(mac, "a loop ends normally after its last file");

        STORAGE.onOpen = STORAGE::endLoop;
        refused("r", null, "the loop ends while a file opens");
        STORAGE.onOpen = () -> {};
        STORAGE.files.clear();
        Looper.drain();
        free(mac, "that file keeps no room");
    }

    /** The loop breaks while an app replaces a file. The Mac must keep the original. */
    private static void cutDuringAWrite(FakeMac mac) throws Exception {
        for (String mode : List.of("w", "wt", "rwt")) {
            for (boolean locked : new boolean[] {false, true}) {
                opened(mode);
                write(STORAGE.files.get(0), 0, "half of");
                check(mac.saved().equals(ORIGINAL) && mac.hasUnsaved(), "nothing is saved yet");
                GuestApplication.locked = locked;
                endLoop();
                GuestApplication.locked = false;
                check(mac.saved().equals(ORIGINAL), mode + " saved half a file: " + mac.saved());
                free(mac, "the cut file is closed");
                STORAGE.files.remove(0).onRelease();
                check(mac.saved().equals(ORIGINAL), "a late release saves nothing");
            }
        }
        // A later edit must reach the file, not what was left of the last one.
        opened("rw");
        write(STORAGE.files.get(0), 0, "ORIG");
        STORAGE.files.remove(0).onRelease();
        check(mac.saved().equals("ORIG" + ORIGINAL.substring(4)), "a later edit is saved: " + mac.saved());

        // Contents that the app had put on the disk are complete. They stay.
        opened("wt");
        write(STORAGE.files.get(0), 0, ORIGINAL);
        STORAGE.files.get(0).onFsync();
        endLoop();
        check(mac.saved().equals(ORIGINAL), "synced contents stay: " + mac.saved());
        free(mac, "the synced file is closed");
        STORAGE.files.clear();

        // A Mac that took the impossible write would save the rest too. Leave the file open.
        mac.acceptsAnything = true;
        opened("wt");
        write(STORAGE.files.get(0), 0, "half of");
        endLoop();
        mac.acceptsAnything = false;
        check(mac.saved().equals(ORIGINAL), "an odd Mac keeps the original too");
        check(mac.handles().size() == 1 && room(APP) == GuestLimits.FOLDER_HANDLES / 2,
                "its room is free all the same");
        STORAGE.files.clear();
        opened("wt");
        write(STORAGE.files.get(0), 0, ORIGINAL);
        STORAGE.files.remove(0).onRelease();
        check(mac.saved().equals(ORIGINAL) && !mac.hasUnsaved(), "another save takes over");
    }

    /** The app has closed a complete file, but its last messages still wait on the handler. */
    private static void savedBeforeTheLoopEnds(FakeMac mac) throws Exception {
        opened("wt");
        ProxyFileDescriptorCallback file = STORAGE.files.remove(0);
        write(file, 0, "a complete ");
        Handler handler = new Handler(new Looper());
        handler.post(() -> write(file, 11, "new file"));
        handler.post(file::onRelease);
        STORAGE.endLoop();
        check(mac.saved().equals(ORIGINAL), "the save is still on its way");
        Looper.drain();
        check(mac.saved().equals("a complete new file"), "a good save was lost: " + mac.saved());
        check(!mac.hasUnsaved(), "nothing is left over");
    }

    /** Giving up one writer must not spoil what another one saves. */
    private static void anotherWriter(FakeMac mac) throws Exception {
        opened("wt");
        ProxyFileDescriptorCallback cut = STORAGE.files.remove(0);
        write(cut, 0, "half of");
        STORAGE.endLoop();
        opened("wt");
        ProxyFileDescriptorCallback whole = STORAGE.files.remove(0);
        write(whole, 0, "from the other app");
        Looper.drain();
        whole.onRelease();
        check(mac.saved().equals("from the other app"), "the other save arrives: " + mac.saved());
        STORAGE.endLoop();
        Looper.drain();
    }

    private static void write(ProxyFileDescriptorCallback file, long offset, String text) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        try {
            check(file.onWrite(offset, bytes.length, bytes) == bytes.length, "a whole write");
        } catch (ErrnoException e) {
            throw new AssertionError(e);
        }
    }

    /** Ends Android's loop, and lets the handler finish what that left behind. */
    private static void endLoop() {
        STORAGE.endLoop();
        Looper.drain();
    }

    /** Without the hidden call, files open and count as they did before it. */
    private static void refusedCall(Error missing, RuntimeException denied) throws Exception {
        // Android is asked again after the service restarts.
        PROVIDER = new MacFolderProvider();
        STORAGE = PROVIDER.context.storage;
        FakeMac mac = new FakeMac(PROVIDER.context, ORIGINAL);
        String refusal = (missing == null ? denied : missing).getClass().getSimpleName();
        Log.warnings.clear();
        STORAGE.hiddenCallMissing = missing;
        STORAGE.hiddenCallDenied = denied;
        Log.expected = true;
        int calls = STORAGE.hiddenCalls;
        for (String mode : List.of("r", "w", "rw")) {
            opened(mode);
        }
        check(STORAGE.files.size() == 3 && mac.handles().size() == 3, "files still open");
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 - 3, "they still count");
        check(STORAGE.hiddenCalls == calls + 1, "Android is asked once");
        check(Log.warnings.size() == 1 && Log.warnings.get(0).contains(refusal),
                "one line in the log: " + Log.warnings);
        for (ProxyFileDescriptorCallback file : List.copyOf(STORAGE.files)) {
            file.onRelease();
        }
        STORAGE.files.clear();
        free(mac, "closing them gives the room back");
        STORAGE.fails = true;
        refused("r", null, "the public call fails");
        STORAGE.fails = false;
        free(mac, "a failed public call keeps no room");
        limit(mac);
        mac.disconnect();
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

    private static void free(FakeMac mac, String what) {
        check(room(APP) == GuestLimits.FOLDER_HANDLES / 2 && mac.handles().isEmpty() && !mac.hasUnsaved(), what
                + ": room for " + room(APP) + ", Mac holds " + mac.handles());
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
