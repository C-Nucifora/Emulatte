package org.local.emulatte.guest;

import android.content.ClipDescription;
import android.content.Context;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;

import java.io.FileDescriptor;
import java.io.RandomAccessFile;
import java.nio.file.Path;

/** Deliver waiting workers in a chosen order without a real Android clipboard. */
final class TextClipboardTest {
    private interface Operation {
        void run() throws RequestException;
    }

    private static void refused(Operation operation) {
        try {
            operation.run();
        } catch (RequestException expected) {
            return;
        }
        throw new AssertionError("expected the clipboard request to be refused");
    }

    public static void main(String[] args) throws Exception {
        try (var connection = new RandomAccessFile(Path.of(args[0], "clipboard").toFile(), "rw")) {
            check(connection.getFD());
        }
        System.out.println("pass: stale and disconnected clipboard writes leave newer copies alone");
    }

    private static void check(FileDescriptor fd) throws RequestException {
        var context = new Context();
        var clipboard = new TextClipboard(context);
        var manager = context.clipboard;
        int[] polls = {0};
        Os.probe = sockets -> {
            if (sockets.length != 1 || sockets[0].fd != fd || sockets[0].events != OsConstants.POLLIN) {
                throw new AssertionError("wrong connection or poll mask");
            }
            if (++polls[0] == 1) throw new ErrnoException("poll", OsConstants.EINTR);
            return 0;
        };
        clipboard.write("second", fd, 2);
        refused(() -> clipboard.write("first", fd, 1));
        if (polls[0] != 2 || manager.writes != 1
                || !manager.current.getDescription().getExtras().getBoolean(ClipDescription.EXTRA_IS_SENSITIVE)) {
            throw new AssertionError("the confirmed, sensitive clip changed");
        }
        refused(clipboard::read);

        Os.probe = sockets -> 1;
        refused(() -> clipboard.write("closed", fd, 4));
        Os.probe = sockets -> { throw new ErrnoException("poll", OsConstants.EBADF); };
        refused(() -> clipboard.write("poll failure", fd, 5));
        Os.probe = sockets -> 0;
        refused(() -> clipboard.write("invalid", new FileDescriptor(), 6));
        GuestApplication.locked = true;
        refused(() -> clipboard.write("locked", fd, 7));
        GuestApplication.locked = false;
        if (manager.writes != 1) throw new AssertionError("a refused request reached Android");
        clipboard.write("live", fd, 3);

        // The clipboard service can apply a write even if it withholds the description.
        manager.canConfirm = false;
        refused(() -> clipboard.write("newer", fd, 9));
        manager.canConfirm = true;
        refused(() -> clipboard.write("older", fd, 8));
        if (manager.writes != 3 || !"newer".contentEquals(manager.current.getItemAt(0).getText())) {
            throw new AssertionError("a late worker replaced an unconfirmed write");
        }
        manager.failAfterWrite = true;
        refused(() -> clipboard.write("applied", fd, 11));
        manager.failAfterWrite = false;
        refused(() -> clipboard.write("late", fd, 10));
        if (manager.writes != 4 || !"applied".contentEquals(manager.current.getItemAt(0).getText())) {
            throw new AssertionError("a late worker replaced a write after an exception");
        }
        clipboard.write("latest", fd, 12);
        if (manager.writes != 5) throw new AssertionError("newer transfers must still work");
    }
}
