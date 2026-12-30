package org.local.emulatte.guest;

import android.os.ParcelFileDescriptor;
import android.system.Os;
import android.system.OsConstants;
import android.util.Log;

import java.io.RandomAccessFile;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

/** Serve one real framed request over a seekable descriptor and observe socket calls. */
final class VsockServerTest {
    public static void main(String[] args) throws Exception {
        Path path = Path.of(args[0], "window-socket");
        var serve = VsockServer.class.getDeclaredMethod(
                "serve", ParcelFileDescriptor.class, long.class, long.class);
        serve.setAccessible(true);
        for (boolean removed : new boolean[] {false, true}) {
            try (RandomAccessFile file = new RandomAccessFile(path.toFile(), "rw")) {
                file.setLength(0);
                file.write(3);
                file.write(Wire.frame("{}"));
                long request = file.length();
                file.seek(0);
                RequestHandler handler = new RequestHandler();
                handler.remove = removed;
                Os.shutdown = null;
                Os.timeout = -1;
                serve.invoke(new VsockServer(handler, 5702),
                        new ParcelFileDescriptor(file.getFD()), 0L, 1L);
                closed(0, 1, "window request");
                if (handler.connectionOrder != 1) throw new AssertionError("missing connection order");
                if (!handler.handled || handler.timeout != 0) {
                    throw new AssertionError("first frame timeout reached the stream");
                }
                if (removed) {
                    if (Os.shutdown != file.getFD() || file.length() != request) {
                        throw new AssertionError("removal must disconnect before the reply");
                    }
                } else if (Os.shutdown != null || file.length() <= request) {
                    throw new AssertionError("an active panel must receive its reply");
                }
                if (handler.context.displays.listener != null) {
                    throw new AssertionError("listener leaked");
                }
            }
        }
        accepts(path);
        Files.delete(path);
        System.out.println("pass: server clears the deadline and interrupts removed panels");
    }

    /** Only a connection that the host made and that got its thread counts as accepted. */
    private static void accepts(Path path) throws Exception {
        try (RandomAccessFile file = new RandomAccessFile(path.toFile(), "rw")) {
            file.setLength(0);
            int[] cid = {OsConstants.VMADDR_CID_HOST};
            int[] accepted = {0};
            Log.expected = true;
            Thread[] worker = new Thread[1];
            VsockServer server = new VsockServer(new RequestHandler(), 5701,
                    socket -> cid[0], task -> worker[0] = new Thread(task));
            Os.connection = null;
            fails(server, accepted);
            closed(0, 0, "accept failed");
            Os.connection = file.getFD();
            ParcelFileDescriptor.dupFails = true;
            fails(server, accepted);
            closed(1, 0, "dup failed");
            ParcelFileDescriptor.dupFails = false;
            Os.closeFails = true;
            fails(server, accepted);
            closed(1, 1, "closing the original failed");
            Os.closeFails = false;
            fails(new VsockServer(new RequestHandler(), 5701,
                    socket -> { throw new Stop(); }, Thread::new), accepted);
            closed(1, 1, "peer CID failed");
            fails(new VsockServer(new RequestHandler(), 5701,
                    socket -> cid[0], task -> { throw new Stop(); }), accepted);
            closed(1, 1, "thread creation failed");
            fails(new VsockServer(new RequestHandler(), 5701, socket -> cid[0],
                    task -> new Thread(task) {
                        @Override public void start() { throw new Stop(); }
                    }), accepted);
            closed(1, 1, "thread start failed");
            cid[0] = 1;
            server.accept(null, () -> accepted[0]++);
            equal(0, accepted[0], "a program in the guest is not the Mac");
            closed(1, 1, "rejected CID");
            Log.expected = false;
            try {
                server.accept(null, () -> accepted[0]++);
                throw new AssertionError("expected rejection log");
            } catch (AssertionError e) {
                if (!"rejected connection from CID 1".equals(e.getMessage())) throw e;
            }
            closed(1, 1, "logging the rejection failed");
            Log.expected = true;
            cid[0] = OsConstants.VMADDR_CID_HOST;
            server.accept(null, () -> accepted[0]++);
            worker[0].join();
            equal(1, accepted[0], "a connection from the host counts");
            closed(1, 1, "host connection");
            try {
                server.accept(null, () -> { throw new Stop(); });
                throw new AssertionError("expected callback failure");
            } catch (Stop expected) {
                worker[0].join();
                closed(1, 1, "callback failed after handoff");
            }

            // The listener's own loop has to see that. A copy that always fails must back off.
            List<Long> waits = new ArrayList<>();
            for (boolean works : new boolean[] {false, true}) {
                waits.clear();
                try {
                    new ListenerRetry().run(handedOn -> {
                        ParcelFileDescriptor.dupFails = !works;
                        server.accept(null, handedOn);
                        worker[0].join();
                        ParcelFileDescriptor.dupFails = true;
                        server.accept(null, handedOn);
                    }, failure -> {}, millis -> {
                        waits.add(millis);
                        if (waits.size() == 4) {
                            throw new Stop();
                        }
                    });
                } catch (Stop expected) {
                    // The real loop has no end.
                }
                List<Long> expected = works
                        ? List.of(500L, 500L, 500L, 500L) : List.of(500L, 1_000L, 2_000L, 4_000L);
                if (!waits.equals(expected)) {
                    throw new AssertionError("waits after " + (works ? "one connection" : "none")
                            + ": " + waits);
                }
                closed(works ? 8 : 4, works ? 4 : 0, "listener retries");
            }
        } finally {
            ParcelFileDescriptor.dupFails = false;
            Os.closeFails = false;
            Os.connection = null;
            Log.expected = false;
        }
    }

    private static final class Stop extends Error {
        private static final long serialVersionUID = 1L;
    }

    private static void fails(VsockServer server, int[] accepted) {
        try {
            server.accept(null, () -> accepted[0]++);
            throw new AssertionError("the accept has to fail");
        } catch (android.system.ErrnoException | java.io.IOException | Stop expected) {
            equal(0, accepted[0], "a failed accept is no connection");
        }
    }

    private static void closed(int originals, int copies, String path) {
        equal(originals, Os.closed, path + ", original closes");
        equal(copies, ParcelFileDescriptor.closed.getAndSet(0), path + ", duplicate closes");
        Os.closed = 0;
    }

    private static void equal(int expected, int actual, String what) {
        if (expected != actual) {
            throw new AssertionError(what + ": " + actual);
        }
    }
}
