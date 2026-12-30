package org.local.emulatte.guest;

import android.os.Binder;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.Looper;
import android.os.ProxyFileDescriptorCallback;
import android.os.storage.StorageManager;
import android.system.ErrnoException;
import android.system.OsConstants;

import java.io.FileNotFoundException;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;

/** Saves Mac files through the real provider and session, with a stand-in for the Mac. */
final class MacFolderSaveTest {
    private static final String ORIGINAL = "original contents";
    private static final MacFolderProvider PROVIDER = new MacFolderProvider();
    private static final StorageManager STORAGE = PROVIDER.context.storage;

    /** Longer than any test takes, in milliseconds. */
    private static final long LONG = 3_600_000;

    private static int sFailed;

    @FunctionalInterface
    private interface Body {
        void run(FakeMac mac) throws Exception;
    }

    public static void main(String[] args) throws Exception {
        for (String mode : List.of("w", "wt", "rwt")) {
            test("a refused replacement suggests a new name for " + mode, mac -> {
                mac.swapError = "swapUnavailable";
                equal("This Mac file can’t be replaced. Save under a new name.", refused(mode));
                check(mac.operations().equals(List.of("prepare", "truncate", "close")),
                        "the failed open did not release its handle");
                equal(ORIGINAL, mac.saved());
                for (String code : List.of("", "unknown")) {
                    mac.swapError = code;
                    equal("The Mac folder is unavailable.", refused(mode));
                }
                ProxyFileDescriptorCallback reader = opened("r");
                equal(ORIGINAL, read(reader));
                reader.onRelease();
                ProxyFileDescriptorCallback editor = opened("rw");
                write(editor, 0, "ORIG");
                editor.onRelease();
                equal("ORIGinal contents", mac.saved());
            });
        }
        test("an empty file needs no swap and accepts an append at offset zero", mac -> {
            mac.edit("");
            mac.swapError = "swapUnavailable";
            ProxyFileDescriptorCallback first = opened("wt");
            write(first, 0, "first");
            equal("first", mac.saved());
            ProxyFileDescriptorCallback append = opened("wa");
            write(append, 0, " and second");
            first.onRelease();
            append.onRelease();
            equal("first and second", mac.saved());
            check(!mac.operations().contains("receipt"), "confirmed an in-place write");
            equal("This Mac file can’t be replaced. Save under a new name.", refused("wt"));
        });
        test("a second writer gets busy even when the swap will fail", mac -> {
            ProxyFileDescriptorCallback first = opened("wt");
            mac.swapError = "swapUnavailable";
            Binder.uid.set(1);
            String reason = refused("rw");
            check(reason.contains("still being saved"), reason);
            fails(OsConstants.EIO, first::onFsync);
            first.onRelease();
            equal(ORIGINAL, mac.saved());
        });
        for (String op : List.of("sync", "close")) {
            test(op + " leaves the original after a late swap refusal", mac -> {
                ProxyFileDescriptorCallback file = opened("wt");
                write(file, 0, "replacement");
                mac.swapError = "swapUnavailable";
                if (op.equals("sync")) {
                    fails(OsConstants.EIO, file::onFsync);
                }
                file.onRelease();
                equal(ORIGINAL, mac.saved());
                ProxyFileDescriptorCallback reader = opened("r");
                equal(ORIGINAL, read(reader));
                reader.onRelease();
            });
            test(op + " confirms the save before a queued open", mac -> confirmedSave(mac, op));
            test(op + " needs no receipt from an older Mac", mac -> {
                mac.old = true;
                confirmedSave(mac, op);
            });
            test(op + " ignores a receipt on a refusal", mac -> {
                ProxyFileDescriptorCallback file = opened("wt");
                mac.edit("Mac edit");
                mac.nextReceipt = "refused";
                if (op.equals("sync")) {
                    fails(OsConstants.EIO, file::onFsync);
                }
                file.onRelease();
                ProxyFileDescriptorCallback reader = opened("r");
                equal("Mac edit", read(reader));
                reader.onRelease();
            });
            test(op + " cannot send the receipt", mac -> failedReceipt(mac, op, null));
            test(op + " rejects an empty receipt", mac -> failedReceipt(mac, op, ""));
            test(op + " rejects a numeric receipt", mac -> failedReceipt(mac, op, 42));
        }
        test("a write reply cannot ask for a receipt", mac -> {
            ProxyFileDescriptorCallback file = opened("rw");
            mac.nextReceipt = "unexpected";
            write(file, 0, "ORIG");
            file.onFsync();
            file.onRelease();
            equal("ORIGinal contents", mac.saved());
        });
        for (String mode : List.of("w", "wt", "rwt")) {
            for (String cause : List.of("Android locked", "open cancelled", "Mac refused")) {
                test("a refused write keeps the original: " + mode + ", " + cause,
                        mac -> refusedWrite(mac, mode, cause));
            }
        }
        test("a sync after a refused write saves nothing", mac -> {
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "half of");
            GuestApplication.locked = true;
            fails(OsConstants.EACCES, () -> write(file, 7, " the new contents"));
            GuestApplication.locked = false;
            fails(OsConstants.EIO, file::onFsync);
            equal(ORIGINAL, mac.saved());
            file.onRelease();
            equal(ORIGINAL, mac.saved());
        });
        for (String mode : List.of("w", "wt", "rwt")) {
            for (String cause : List.of("Android locked", "open cancelled")) {
                test("a refused sync keeps the original: " + mode + ", " + cause,
                        mac -> refusedSync(mac, mode, cause));
            }
        }
        test("a sync that the Mac refused does not succeed the next time", mac -> {
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "from Android");
            mac.edit("from the Mac");
            fails(OsConstants.EIO, file::onFsync);
            fails(OsConstants.EIO, file::onFsync);
            fails(OsConstants.EIO, () -> write(file, 0, "x"));
            file.onRelease();
            equal("from the Mac", mac.saved());
        });
        test("only an unfinished save is abandoned, so an older Mac goes on", mac -> {
            mac.old = true;
            CancellationSignal signal = new CancellationSignal();
            for (String mode : List.of("r", "rw", "wt")) {
                signal.cancelled = false;
                // While the provider waits for the Mac to open the file.
                mac.onOpen = () -> signal.cancelled = true;
                try {
                    PROVIDER.openDocument("file", mode, signal);
                    throw new AssertionError("opened a cancelled file");
                } catch (IllegalStateException expected) {
                    // The app asked for this.
                }
                mac.onOpen = () -> {};
                check(last(mac).equals("close"), "gave up an open for " + mode);
            }
            ProxyFileDescriptorCallback editor = opened("rw");
            write(editor, 0, "ORIG");
            fails(OsConstants.EIO, () -> write(editor, 1 << 20, "x"));
            editor.onRelease();
            check(last(mac).equals("close"), "gave up an edit in place");
            ProxyFileDescriptorCallback synced = opened("wt");
            write(synced, 0, "synced");
            synced.onFsync();
            fails(OsConstants.EIO, () -> write(synced, 1 << 20, "x"));
            synced.onRelease();
            check(last(mac).equals("close"), "gave up a synced file");
            equal("synced", mac.saved());
            check(MacFolderSession.current() != null, "the share ended");
        });
        for (String mode : List.of("rw", "wt")) {
            test("a new save wakes opens waiting on a refused sync: " + mode, mac -> {
                PROVIDER.saveWaitMillis = GuestLimits.FOLDER_SAVE_WAIT_MILLIS;
                ProxyFileDescriptorCallback first = opened("wt");
                Waiting again = waiting("file", mode);
                mac.edit("Mac edit");
                fails(OsConstants.EIO, first::onFsync);
                // The Mac dropped the draft, but Android still has the first descriptor.
                // The queued open can add its own proxy before openDocument returns.
                int index = STORAGE.files.size();
                PROVIDER.openDocument("file", "wt", null);
                ProxyFileDescriptorCallback next = STORAGE.files.remove(index);
                first.onRelease();
                write(next, 0, "fresh");
                next.onRelease();
                if (mode.equals("wt")) {
                    failedReplacement(mac, again);
                } else {
                    again.open().get(30, TimeUnit.SECONDS);
                    ProxyFileDescriptorCallback reader =
                            STORAGE.files.remove(STORAGE.files.size() - 1);
                    equal("fresh", read(reader));
                    reader.onRelease();
                }
                equal("fresh", mac.saved());
            });
            test("an app waits for its own late close: " + mode, mac -> {
                PROVIDER.saveWaitMillis = LONG;
                ProxyFileDescriptorCallback file = opened("wt");
                write(file, 0, "saved text");
                CompletableFuture<Integer> again = reopen("file", mode, null);
                mac.awaitBusy();
                file.onRelease();
                again.get(30, TimeUnit.SECONDS);
                equal("saved text", mac.saved());
                check(STORAGE.size == (mode.equals("rw") ? 10 : 0), "size " + STORAGE.size);
                STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
                equal(mode.equals("rw") ? "saved text" : "", mac.saved());
            });
        }
        for (String mode : List.of("w", "wt", "rwt")) {
            for (String cause : List.of("write", "sync", "close", "cancelled", "locked", "loop ended")) {
                test("a queued replacement preserves the Mac edit: " + mode + ", " + cause,
                        mac -> queuedReplacement(mac, mode, cause));
            }
        }
        test("a late close of a failed save gives the original back", mac -> {
            PROVIDER.saveWaitMillis = LONG;
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "half of");
            fails(OsConstants.EIO, () -> write(file, 1 << 20, "x"));
            CompletableFuture<Integer> again = reopen("file", "rw", null);
            mac.awaitBusy();
            file.onRelease();
            again.get(30, TimeUnit.SECONDS);
            check(STORAGE.size == ORIGINAL.length(), "size " + STORAGE.size);
            STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
            equal(ORIGINAL, mac.saved());
        });
        test("a close that never comes ends the wait", mac -> {
            check(GuestLimits.FOLDER_SAVE_WAIT_MILLIS == 2_000, "the wait that the README states");
            PROVIDER.saveWaitMillis = 50;
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "still ");
            long start = System.nanoTime();
            String reason = refused("rw");
            check(System.nanoTime() - start >= 50_000_000, "it did not wait");
            check(reason.contains("still being saved"), reason);
            write(file, 6, "going");
            file.onRelease();
            equal("still going", mac.saved());
        });
        test("another app does not wait", mac -> {
            PROVIDER.saveWaitMillis = LONG;
            ProxyFileDescriptorCallback file = opened("wt");
            Binder.uid.set(1);
            CompletableFuture<Integer> other = reopen("file", "rw", null);
            mac.awaitBusy();
            // An open that waited would now succeed.
            file.onRelease();
            busy(other);
        });
        test("an app that keeps its save open waits only once", mac -> {
            PROVIDER.saveWaitMillis = 50;
            ProxyFileDescriptorCallback file = opened("wt");
            ProxyFileDescriptorCallback other = opened("other", "wt");
            refused("rw");
            // Another wait would now outlast the test.
            PROVIDER.saveWaitMillis = LONG;
            busy(reopen("file", "rw", null));
            busy(reopen("other", "wt", null));
            other.onRelease();
            write(file, 0, "first save");
            file.onRelease();
            // The next save is a new one.
            ProxyFileDescriptorCallback next = opened("wt");
            Waiting again = waiting("file", "rw");
            next.onRelease();
            again.open().get(30, TimeUnit.SECONDS);
            STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
        });
        test("a slow Mac does not end the wait for the app's other saves", mac -> {
            PROVIDER.saveWaitMillis = 50;
            ProxyFileDescriptorCallback file = opened("wt");
            ProxyFileDescriptorCallback other = opened("other", "wt");
            ProxyFileDescriptorCallback third = opened("third", "wt");
            CancellationSignal signal = new CancellationSignal();
            // One close arrives while the open waits for another.
            signal.onListen = other::onRelease;
            busy(reopen("file", "rw", signal));
            PROVIDER.saveWaitMillis = LONG;
            busy(reopen("file", "rw", null));
            Waiting again = waiting("third", "rw");
            third.onRelease();
            again.open().get(30, TimeUnit.SECONDS);
            STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
            file.onRelease();
        });
        test("a cancelled open does not stand behind a slow request", mac -> {
            PROVIDER.saveWaitMillis = LONG;
            ProxyFileDescriptorCallback file = opened("wt");
            Waiting open = waiting("file", "rw");
            // A request holds this until the Mac answers.
            synchronized (MacFolderSession.current()) {
                open.signal().cancel();
                try {
                    open.open().get(30, TimeUnit.SECONDS);
                    throw new AssertionError("opened a cancelled file");
                } catch (ExecutionException expected) {
                    check(expected.getCause() instanceof IllegalStateException, "" + expected);
                }
            }
            file.onRelease();
        });
        test("a cancelled open stops waiting at once", mac -> {
            PROVIDER.saveWaitMillis = LONG;
            ProxyFileDescriptorCallback file = opened("wt");
            Waiting first = waiting("file", "rw");
            first.signal().cancel();
            try {
                first.open().get(30, TimeUnit.SECONDS);
                throw new AssertionError("opened a cancelled file");
            } catch (ExecutionException expected) {
                check(expected.getCause() instanceof IllegalStateException, "" + expected);
            }
            // That says nothing about the save, so the next open waits for it.
            Waiting second = waiting("file", "rw");
            file.onRelease();
            second.open().get(30, TimeUnit.SECONDS);
            STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
        });
        test("one app's waiting opens leave room for another app", mac -> {
            PROVIDER.saveWaitMillis = LONG;
            ProxyFileDescriptorCallback file = opened("wt");
            List<Waiting> own = new ArrayList<>();
            for (int i = 0; i < GuestLimits.FOLDER_SAVE_WAITS_PER_APP; i++) {
                own.add(waiting("file", "rw"));
            }
            busy(reopen("file", "rw", null));
            Binder.uid.set(1);
            ProxyFileDescriptorCallback other = opened("other", "wt");
            Waiting honest = waiting("other", "rw");
            other.onRelease();
            honest.open().get(30, TimeUnit.SECONDS);
            file.onRelease();
            for (Waiting open : own) {
                open.open().get(30, TimeUnit.SECONDS);
            }
            // All of these have waited. None of them still counts.
            for (int i = 0; i < GuestLimits.FOLDER_SAVE_WAITS; i++) {
                // Only replacing a nonempty file holds off another writer.
                mac.edit(ORIGINAL);
                ProxyFileDescriptorCallback late = opened("wt");
                Waiting again = waiting("file", "wt");
                late.onRelease();
                again.open().get(30, TimeUnit.SECONDS);
                STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
            }
            List.copyOf(STORAGE.files).forEach(ProxyFileDescriptorCallback::onRelease);
        });
        test("the end of the share ends the wait", mac -> {
            PROVIDER.saveWaitMillis = LONG;
            ProxyFileDescriptorCallback file = opened("wt");
            CompletableFuture<Integer> again = reopen("file", "rw", null);
            mac.awaitBusy();
            mac.disconnect();
            try {
                again.get(30, TimeUnit.SECONDS);
                throw new AssertionError("opened a file without a share");
            } catch (ExecutionException expected) {
                check(expected.getCause().getMessage().contains("unavailable"), "" + expected);
            } finally {
                file.onRelease();
            }
        });
        test("a failed save is given up while Android is still locked", mac -> {
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "half of");
            GuestApplication.locked = true;
            fails(OsConstants.EACCES, () -> write(file, 7, "x"));
            file.onRelease();
            equal(ORIGINAL, mac.saved());
        });
        test("a complete save arrives, also while Android is locked", mac -> {
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "all of it");
            equal(ORIGINAL, mac.saved());
            GuestApplication.locked = true;
            file.onRelease();
            equal("all of it", mac.saved());
        });
        test("a synced save stays when a later write fails", mac -> {
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "synced");
            file.onFsync();
            fails(OsConstants.EIO, () -> write(file, 1 << 20, "x"));
            file.onRelease();
            equal("synced", mac.saved());
        });
        for (String mode : List.of("rw", "wa", "w", "wt", "rwt")) {
            test("a second writer is refused and the first save arrives: " + mode, mac -> {
                ProxyFileDescriptorCallback first = opened("wt");
                write(first, 0, "from the ");
                Binder.uid.set(1);
                String reason = refused(mode);
                check(reason.contains("still being saved"), reason);
                write(first, 9, "first app");
                first.onRelease();
                equal("from the first app", mac.saved());
                ProxyFileDescriptorCallback second = opened("rw");
                write(second, 0, "FROM");
                second.onRelease();
                equal("FROM the first app", mac.saved());
            });
        }
        test("a writer that was there first learns that its next write failed", mac -> {
            ProxyFileDescriptorCallback early = opened("rw");
            write(early, 0, "ORIG");
            ProxyFileDescriptorCallback replacing = opened("wt");
            write(replacing, 0, "replaced");
            fails(OsConstants.EBUSY, () -> write(early, 0, "x"));
            early.onRelease();
            replacing.onRelease();
            equal("replaced", mac.saved());
        });
        test("an app that saves, closes and opens at once meets no busy file", mac -> {
            for (String mode : List.of("rw", "wt")) {
                ProxyFileDescriptorCallback file = opened("wt");
                write(file, 0, "saved text");
                // The close is still on its way when the app opens the file again.
                new Handler(new Looper()).post(file::onRelease);
                ProxyFileDescriptorCallback again = opened(mode);
                equal("saved text", mac.saved());
                check(STORAGE.size == (mode.equals("rw") ? 10 : 0), "size " + STORAGE.size);
                write(again, 0, "SAVED text");
                again.onRelease();
                equal("SAVED text", mac.saved());
            }
        });
        test("a reader sees the new contents, and an error once they are dropped", mac -> {
            ProxyFileDescriptorCallback writer = opened("wt");
            write(writer, 0, "half of");
            ProxyFileDescriptorCallback reader = opened("r");
            check(STORAGE.size == 7, "size " + STORAGE.size);
            equal("half of", read(reader));
            fails(OsConstants.EIO, () -> write(writer, 1 << 20, "x"));
            writer.onRelease();
            fails(OsConstants.EIO, () -> read(reader));
            reader.onRelease();
            ProxyFileDescriptorCallback later = opened("r");
            equal(ORIGINAL, read(later));
            later.onRelease();
        });
        test("a failed edit in place frees its handle and keeps what it wrote before", mac -> {
            ProxyFileDescriptorCallback file = opened("rw");
            write(file, 0, "ORIG");
            fails(OsConstants.EIO, () -> write(file, 1 << 20, "x"));
            fails(OsConstants.EIO, () -> write(file, 0, "x"));
            file.onRelease();
            equal("ORIGinal contents", mac.saved());
        });
        test("an open that fails on the way changes nothing", mac -> {
            CancellationSignal signal = new CancellationSignal();
            STORAGE.onOpen = () -> signal.cancelled = true;
            try {
                PROVIDER.openDocument("file", "wt", signal);
                throw new AssertionError("opened a cancelled file");
            } catch (IllegalStateException expected) {
                // The app asked for this.
            }
            STORAGE.onOpen = () -> {};
            STORAGE.files.remove(0).onRelease();
            STORAGE.fails = true;
            refused("wt");
            STORAGE.fails = false;
            // Android asks for the size of a file that the Mac does not know.
            try {
                PROVIDER.openDocument("missing", "r", null);
                throw new AssertionError("opened a missing file");
            } catch (FileNotFoundException expected) {
                STORAGE.files.remove(0).onRelease();
            }
            equal(ORIGINAL, mac.saved());
        });
        test("an older Mac ends the share and keeps the original", mac -> {
            mac.old = true;
            ProxyFileDescriptorCallback file = opened("wt");
            write(file, 0, "half of");
            fails(OsConstants.EIO, () -> write(file, 1 << 20, "x"));
            file.onRelease();
            equal(ORIGINAL, mac.saved());
            check(mac.operations().stream().noneMatch(op -> op.equals("close")), "no close");
        });
        if (sFailed > 0) {
            throw new AssertionError(sFailed + " Mac folder save tests failed");
        }
    }

    private static void confirmedSave(FakeMac mac, String op) throws Exception {
        PROVIDER.saveWaitMillis = LONG;
        ProxyFileDescriptorCallback file = opened("wt");
        write(file, 0, "saved");
        CompletableFuture<Boolean> saved = MacFolderSession.current().saveBy(0, "file");
        Waiting again = waiting("file", "wt");
        mac.operations();
        mac.onReceipt = () -> check(!saved.isDone(), "the save ended before its receipt");
        if (op.equals("sync")) {
            file.onFsync();
        } else {
            file.onRelease();
        }
        again.open().get(30, TimeUnit.SECONDS);
        check(saved.getNow(false), "the save failed");
        List<String> operations = mac.operations();
        check(operations.equals(mac.old ? List.of(op, "prepare", "truncate")
                : List.of(op, "receipt", "prepare", "truncate")), "received " + operations);
        mac.onReceipt = null;
        equal("saved", mac.saved());
        if (op.equals("sync")) {
            file.onRelease();
        }
        ProxyFileDescriptorCallback next = STORAGE.files.get(STORAGE.files.size() - 1);
        write(next, 0, "next save");
        next.onFsync();
        next.onFsync();
        next.onRelease();
        equal("next save", mac.saved());
    }

    private static void failedReceipt(FakeMac mac, String op, Object malformed) throws Exception {
        PROVIDER.saveWaitMillis = LONG;
        MacFolderSession session = MacFolderSession.current();
        String handle = session.open("file", "wt", true);
        session.truncate(handle, "file", 0, () -> false);
        Waiting again = waiting("file", "wt");
        mac.nextReceipt = malformed;
        mac.onReceipt = () -> {
            check(malformed == null, "echoed a malformed receipt");
            throw new IOException("receipt write failed");
        };
        try {
            if (op.equals("sync")) {
                session.sync(handle);
            } else {
                session.close(handle);
            }
            throw new AssertionError("the save succeeded without a receipt");
        } catch (IOException expected) {
            check(MacFolderSession.current() == null, "the share stayed open");
        }
        failedReplacement(mac, again);
        mac.disconnect();
    }

    private static void queuedReplacement(FakeMac mac, String mode, String cause) throws Exception {
        PROVIDER.saveWaitMillis = LONG;
        CancellationSignal signal = new CancellationSignal();
        PROVIDER.openDocument("file", "wt", signal);
        ProxyFileDescriptorCallback file = STORAGE.files.remove(0);
        write(file, 0, "from Android");
        Waiting again = waiting("file", mode);
        mac.edit("from the Mac");
        switch (cause) {
            case "write" -> fails(OsConstants.EIO, () -> write(file, 1 << 20, "x"));
            case "sync" -> fails(OsConstants.EIO, file::onFsync);
            case "cancelled" -> {
                signal.cancel();
                fails(OsConstants.ECANCELED, file::onFsync);
            }
            case "locked" -> {
                GuestApplication.locked = true;
                fails(OsConstants.EACCES, () -> write(file, 0, "x"));
                GuestApplication.locked = false;
            }
            case "loop ended" -> ((MacFolderLoops.OpenFile) file).abandon();
            case "close" -> {} // The Mac detects the conflict when the descriptor closes.
            default -> throw new AssertionError(cause);
        }
        file.onRelease();
        failedReplacement(mac, again);
        equal("from the Mac", mac.saved());
        ProxyFileDescriptorCallback fresh = opened(mode);
        write(fresh, 0, "checked and saved");
        fresh.onRelease();
        equal("checked and saved", mac.saved());
    }

    private static void failedReplacement(FakeMac mac, Waiting again) throws Exception {
        try {
            again.open().get(30, TimeUnit.SECONDS);
            STORAGE.files.get(STORAGE.files.size() - 1).onRelease();
            throw new AssertionError("retried the open and saved '" + mac.saved() + "'");
        } catch (ExecutionException expected) {
            check(expected.getCause() instanceof FileNotFoundException e
                    && e.getMessage().contains("save failed"), "" + expected);
        }
    }

    private static void refusedWrite(FakeMac mac, String mode, String cause) throws Exception {
        CancellationSignal signal = new CancellationSignal();
        PROVIDER.openDocument("file", mode, signal);
        ProxyFileDescriptorCallback file = STORAGE.files.remove(0);
        write(file, 0, "half of");
        mac.operations();
        GuestApplication.locked = cause.equals("Android locked");
        signal.cancelled = cause.equals("open cancelled");
        fails(GuestApplication.locked ? OsConstants.EACCES
                        : signal.cancelled ? OsConstants.ECANCELED : OsConstants.EIO,
                () -> write(file, cause.equals("Mac refused") ? 1 << 20 : 7, " the new contents"));
        GuestApplication.locked = signal.cancelled = false;
        // The cause has gone. The missing part has not come back.
        fails(OsConstants.EIO, () -> write(file, 7, " the new contents"));
        file.onRelease();
        equal(ORIGINAL, mac.saved());
        List<String> operations = mac.operations();
        check(operations.equals(cause.equals("Mac refused") ? List.of("write", "abandon")
                : List.of("abandon")), "the Mac was asked for " + operations);
    }

    private static void refusedSync(FakeMac mac, String mode, String cause) throws Exception {
        CancellationSignal signal = new CancellationSignal();
        PROVIDER.openDocument("file", mode, signal);
        ProxyFileDescriptorCallback file = STORAGE.files.remove(0);
        write(file, 0, "half of");
        mac.operations();
        GuestApplication.locked = cause.equals("Android locked");
        signal.cancelled = !GuestApplication.locked;
        fails(signal.cancelled ? OsConstants.ECANCELED : OsConstants.EACCES, file::onFsync);
        GuestApplication.locked = signal.cancelled = false;
        // The app may try once more before it gives up.
        fails(OsConstants.EIO, file::onFsync);
        fails(OsConstants.EIO, () -> write(file, 7, " the new contents"));
        file.onRelease();
        equal(ORIGINAL, mac.saved());
        List<String> operations = mac.operations();
        check(operations.equals(List.of("abandon")), "the Mac was asked for " + operations);
    }

    /** Opens the file on a thread of its own, as Android does for every app. */
    private static CompletableFuture<Integer> reopen(String id, String mode,
            CancellationSignal signal) {
        CompletableFuture<Integer> result = new CompletableFuture<>();
        Thread app = new Thread(() -> {
            try {
                PROVIDER.openDocument(id, mode, signal);
                result.complete(0);
            } catch (Throwable t) {
                result.completeExceptionally(t);
            }
        });
        app.setDaemon(true);
        app.start();
        return result;
    }

    private record Waiting(CompletableFuture<Integer> open, CancellationSignal signal) {}

    /** Returns once the open waits for an earlier save. */
    private static Waiting waiting(String id, String mode) throws Exception {
        CancellationSignal signal = new CancellationSignal();
        CountDownLatch waits = new CountDownLatch(1);
        signal.onListen = waits::countDown;
        Waiting result = new Waiting(reopen(id, mode, signal), signal);
        check(waits.await(30, TimeUnit.SECONDS), "it does not wait");
        return result;
    }

    private static void busy(CompletableFuture<Integer> open) throws Exception {
        try {
            open.get(30, TimeUnit.SECONDS);
        } catch (ExecutionException expected) {
            check(expected.getCause().getMessage().contains("still being saved"), "" + expected);
            return;
        }
        throw new AssertionError("opened a busy file");
    }

    private static String last(FakeMac mac) {
        List<String> operations = mac.operations();
        return operations.get(operations.size() - 1);
    }

    private static ProxyFileDescriptorCallback opened(String mode) throws Exception {
        return opened("file", mode);
    }

    private static ProxyFileDescriptorCallback opened(String id, String mode) throws Exception {
        PROVIDER.openDocument(id, mode, null);
        return STORAGE.files.remove(STORAGE.files.size() - 1);
    }

    private static String refused(String mode) {
        int files = STORAGE.files.size();
        try {
            PROVIDER.openDocument("file", mode, null);
        } catch (FileNotFoundException expected) {
            if (STORAGE.files.size() > files) {
                // Android releases the proxy that the provider gave up.
                STORAGE.files.remove(files).onRelease();
            }
            return expected.getMessage();
        }
        throw new AssertionError("opened the file for " + mode);
    }

    private static void write(ProxyFileDescriptorCallback file, long offset, String text)
            throws ErrnoException {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        check(file.onWrite(offset, bytes.length, bytes) == bytes.length, "a whole write");
    }

    private static String read(ProxyFileDescriptorCallback file) throws ErrnoException {
        byte[] bytes = new byte[100];
        return new String(bytes, 0, file.onRead(0, bytes.length, bytes), StandardCharsets.UTF_8);
    }

    @FunctionalInterface
    private interface Call {
        void run() throws ErrnoException;
    }

    private static void fails(int errno, Call call) {
        try {
            call.run();
        } catch (ErrnoException expected) {
            check(expected.errno == errno, "error " + expected.errno + ", not " + errno);
            return;
        }
        throw new AssertionError("the app was told that it worked");
    }

    private static void test(String name, Body body) throws Exception {
        FakeMac mac = new FakeMac(PROVIDER.context, ORIGINAL);
        try {
            body.run(mac);
            Looper.drain();
            check(mac.openFiles() == 0 || mac.old, "the Mac still has open files");
            check(!mac.hasUnsaved() || mac.old, "the Mac still has unsaved contents");
            System.out.println("ok   save: " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL save: " + name + ": " + t);
        } finally {
            GuestApplication.locked = false;
            PROVIDER.saveWaitMillis = 0;
            Binder.uid.set(0);
            STORAGE.fails = false;
            STORAGE.onOpen = () -> {};
            STORAGE.files.clear();
            Looper.drain();
            mac.disconnect();
        }
    }

    private static void equal(String expected, String actual) {
        check(expected.equals(actual), "expected \"" + expected + "\", got \"" + actual + "\"");
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }
}
