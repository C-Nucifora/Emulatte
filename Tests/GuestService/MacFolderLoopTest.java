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
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;

/** Ends Android's loops with files open, and counts what the provider keeps reserved. */
final class MacFolderLoopTest {
    private static final int APP = 10_001;
    private static final int OTHER = 10_002;
    private static final int HALF = GuestLimits.FOLDER_HANDLES / 2;
    private static final String ORIGINAL = "original contents";

    private static MacFolderProvider sProvider;
    private static StorageManager sStorage;
    private static int sFailed;

    @FunctionalInterface
    private interface Body {
        void run(FakeMac mac) throws Exception;
    }

    public static void main(String[] args) throws Exception {
        test("every way to end an open gives its room back", mac -> {
            check(HALF > 1 && room(APP) == HALF, "one app gets half");
            opened("r");
            check(room(APP) == HALF - 1, "an open file takes room");
            ProxyFileDescriptorCallback first = last();
            first.onRelease();
            free(mac, "closed");
            first.onRelease();
            free(mac, "released twice");
            refused("missing", "r", null);
            free(mac, "refused by the Mac");
            sStorage.fails = true;
            refused("file", "w", null);
            sStorage.fails = false;
            free(mac, "no proxy");
            CancellationSignal signal = new CancellationSignal();
            sStorage.onOpen = () -> signal.cancelled = true;
            refused("file", "w", signal);
            sStorage.onOpen = () -> {};
            free(mac, "cancelled");
            sStorage.onOpen = () -> {
                throw new AssertionError("Android");
            };
            try {
                open("file", "w", null);
                throw new IllegalStateException("opened");
            } catch (AssertionError expected) {
                // Any other fault in Android.
            }
            sStorage.onOpen = () -> {};
            free(mac, "a fault in Android");
        });
        test("one app stops at half and another goes on", mac -> {
            for (int i = 0; i < HALF; i++) {
                opened("r");
            }
            String reason = refused("file", "r", null);
            check(reason.contains("Too many Mac files are open"), reason);
            check(mac.openFiles() == HALF, "the Mac is not asked past the limit");
            Binder.uid.set(OTHER);
            opened("r");
            Binder.uid.set(APP);
            closeAll();
        });
        test("files outlive their share", mac -> {
            opened("rw");
            mac.disconnect();
            check(room(APP) == HALF - 1, "the file still counts");
            last().onRelease();
            check(room(APP) == HALF, "until its release");
        });
        test("the end of a loop releases what it left open", mac -> {
            opened("r");
            opened("rw");
            ProxyFileDescriptorCallback closed = sStorage.files.get(0);
            closed.onRelease();
            endLoop();
            free(mac, "the loop ended");
            closeAll();
            free(mac, "late releases");
            // Only its own end releases the files of the next loop.
            opened("r");
            check(room(APP) == HALF - 1, "a new loop has its own files");
            last().onRelease();
            endLoop();
            free(mac, "an ordinary end");
        });
        test("a loop that ends while a file opens leaves nothing", mac -> {
            sStorage.onOpen = sStorage::endLoop;
            refused("file", "wt", null);
            sStorage.onOpen = () -> {};
            Looper.drain();
            free(mac, "ended in the proxy call");
            // The clean-up can run while the open waits for its handle on the Mac.
            for (String mode : List.of("rw", "wt")) {
                Thread cleanUp = new Thread(Looper::drain);
                cleanUp.setDaemon(true);
                mac.onOpen = () -> {
                    sStorage.endLoop();
                    cleanUp.start();
                    try {
                        // It has to wait for this open, so it does not end here.
                        cleanUp.join(500);
                    } catch (InterruptedException e) {
                        throw new AssertionError(e);
                    }
                };
                refused("file", mode, null);
                mac.onOpen = () -> {};
                cleanUp.join(30_000);
                free(mac, "ended on the Mac's side");
            }
            check(mac.saved().equals(ORIGINAL), "saved " + mac.saved());
        });
        for (String mode : List.of("w", "wt", "rwt")) {
            for (boolean locked : new boolean[] {false, true}) {
                test("a broken loop keeps the original: " + mode + (locked ? ", locked" : ""),
                        mac -> {
                            ProxyFileDescriptorCallback file = opened(mode);
                            write(file, 0, "half of");
                            check(mac.hasUnsaved(), "nothing is saved yet");
                            mac.operations();
                            GuestApplication.locked = locked;
                            endLoop();
                            GuestApplication.locked = false;
                            check(mac.operations().equals(List.of("abandon")), "one request");
                            check(mac.saved().equals(ORIGINAL), "saved " + mac.saved());
                            free(mac, "the cut file");
                            file.onRelease();
                            check(mac.saved().equals(ORIGINAL), "a late release saves nothing");
                        });
            }
        }
        test("a broken loop keeps what was synced or edited in place", mac -> {
            mac.old = true;
            write(opened("rw"), 0, "ORIG");
            endLoop();
            check(mac.saved().equals("ORIGinal contents"), "saved " + mac.saved());
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "synced");
            file.onFsync();
            endLoop();
            check(mac.saved().equals("synced"), "saved " + mac.saved());
            check(MacFolderSession.current() != null, "an older Mac goes on");
        });
        test("a save that was complete before the loop broke arrives", mac -> {
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "a complete ");
            Handler handler = new Handler(new Looper());
            handler.post(() -> write(file, 11, "new file"));
            handler.post(file::onRelease);
            sStorage.endLoop();
            check(mac.saved().equals(ORIGINAL), "the save is still on its way");
            Looper.drain();
            check(mac.saved().equals("a complete new file"), "a good save was lost: " + mac.saved());
        });
        test("another app cannot join a save that its loop has lost", mac -> {
            write(opened("wt"), 0, "half of");
            // Android starts a new loop before the thread of the broken one has ended.
            Runnable end = sStorage.replaceLoop();
            Binder.uid.set(OTHER);
            refused("file", "rw", null);
            end.run();
            Looper.drain();
            check(mac.saved().equals(ORIGINAL), "saved " + mac.saved());
            write(opened("rw"), 0, "ORIG");
            last().onRelease();
            check(mac.saved().equals("ORIGinal contents"), "a later edit arrives: " + mac.saved());
        });
        test("the same app waits until its lost save is dropped", mac -> {
            sProvider.saveWaitMillis = 3_600_000;
            write(opened("wt"), 0, "half of");
            Runnable end = sStorage.replaceLoop();
            CompletableFuture<Void> opened = new CompletableFuture<>();
            Thread app = new Thread(() -> {
                try {
                    write(opened("rw"), 0, "ORIG");
                    opened.complete(null);
                } catch (Throwable t) {
                    opened.completeExceptionally(t);
                }
            });
            app.setDaemon(true);
            app.start();
            mac.awaitBusy();
            end.run();
            Looper.drain();
            opened.get(30, TimeUnit.SECONDS);
            last().onRelease();
            check(mac.saved().equals("ORIGinal contents"), "its edit arrives: " + mac.saved());
        });
        for (Throwable refusal : List.of(new NoSuchMethodError(), new IllegalAccessError(),
                new SecurityException(), new UnsupportedOperationException(),
                new IllegalArgumentException())) {
            test("files open without the hidden call: " + refusal, mac -> publicCall(mac, refusal));
        }
        if (sFailed > 0) {
            throw new AssertionError(sFailed + " Mac folder loop tests failed");
        }
    }

    private static void publicCall(FakeMac mac, Throwable refusal) throws Exception {
        sStorage.hiddenCallFails = refusal;
        Log.expected = true;
        // Two apps open their first files at once.
        sStorage.onHiddenCall = () -> {
            sStorage.onHiddenCall = () -> {};
            try {
                opened("r");
            } catch (Exception e) {
                throw new AssertionError(e);
            }
        };
        for (String mode : List.of("r", "w", "r")) {
            opened(mode);
        }
        check(sStorage.hiddenCalls == 2, "asked " + sStorage.hiddenCalls + " times");
        check(Log.warnings.size() == 1
                && Log.warnings.get(0).contains(refusal.getClass().getSimpleName()),
                "one line in the log: " + Log.warnings);
        check(mac.openFiles() == 4 && room(APP) == HALF - 4, "they count");
        closeAll();
        sStorage.fails = true;
        refused("file", "r", null);
    }

    private static void open(String id, String mode, CancellationSignal signal)
            throws FileNotFoundException {
        sProvider.openDocument(id, mode, signal);
    }

    private static ProxyFileDescriptorCallback opened(String mode) throws Exception {
        open("file", mode, null);
        return last();
    }

    private static ProxyFileDescriptorCallback last() {
        return sStorage.files.get(sStorage.files.size() - 1);
    }

    private static String refused(String id, String mode, CancellationSignal signal) {
        try {
            open(id, mode, signal);
        } catch (FileNotFoundException | IllegalStateException expected) {
            return expected.getMessage();
        }
        throw new AssertionError("opened " + id + " for " + mode);
    }

    private static void closeAll() {
        List.copyOf(sStorage.files).forEach(ProxyFileDescriptorCallback::onRelease);
        sStorage.files.clear();
    }

    /** Ends Android's loop, and lets the handler finish what that left behind. */
    private static void endLoop() {
        sStorage.endLoop();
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

    private static void free(FakeMac mac, String what) {
        check(room(APP) == HALF && mac.openFiles() == 0 && !mac.hasUnsaved(), what
                + ": room for " + room(APP) + ", the Mac holds " + mac.openFiles());
    }

    /** How many more files this app could open now. */
    private static int room(int uid) {
        int count = 0;
        while (count <= GuestLimits.FOLDER_HANDLES && MacFolderOpens.SHARED.reserve(uid)) {
            count++;
        }
        for (int i = 0; i < count; i++) {
            MacFolderOpens.SHARED.release(uid);
        }
        return count;
    }

    private static void test(String name, Body body) throws Exception {
        // Android is asked for the hidden call again after the service restarts.
        sProvider = new MacFolderProvider();
        sProvider.saveWaitMillis = 0;
        sStorage = sProvider.context.storage;
        Binder.uid.set(APP);
        Log.warnings.clear();
        FakeMac mac = new FakeMac(sProvider.context, ORIGINAL);
        try {
            body.run(mac);
            sStorage.onOpen = () -> {};
            closeAll();
            Looper.drain();
            free(mac, "at the end");
            Binder.uid.set(OTHER);
            check(room(OTHER) == HALF, "the other app at the end");
            System.out.println("ok   loop: " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL loop: " + name + ": " + t);
        } finally {
            GuestApplication.locked = false;
            Log.expected = false;
            closeAll();
            Looper.drain();
            mac.disconnect();
        }
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }
}
