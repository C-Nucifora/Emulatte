package org.local.emulatte.guest;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.Closeable;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Host-JVM regression tests for ExportStream. Run them with run.sh. */
final class ExportStreamTest {
    private static final Wire.AccessCheck ALLOWED = () -> {};
    private static final ExportStream.Check CONNECTED = () -> {};
    private static final ExportStream.Check GONE = () -> {
        throw new ExportStream.Disconnected();
    };

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("cancel: a provider that never answers a read does not hold the export", () -> {
            CountDownLatch closed = new CountDownLatch(1);
            Stuck file = new Stuck(closed);
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            try (ExportStream stream = new ExportStream(GONE)) {
                InputStream opened = stream.open(() -> file);
                fails(ExportStream.Disconnected.class, () -> stream.copy(
                        opened, -1, new DataOutputStream(out), Long.MAX_VALUE, ALLOWED));
            }
            check(out.size() == 0);
            // Closing wakes a reader that waits on a pipe.
            check(closed.await(5, TimeUnit.SECONDS));
        });
        test("cancel: a close that never returns does not hold the export", () -> {
            try (ExportStream stream = new ExportStream(CONNECTED)) {
                stream.<Closeable>open(() -> ExportStreamTest::sleepForever);
            }
        });
        test("cancel: a file that opens too late is closed", () -> {
            CountDownLatch answer = new CountDownLatch(1);
            CountDownLatch closed = new CountDownLatch(1);
            try (ExportStream stream = new ExportStream(GONE)) {
                fails(ExportStream.Disconnected.class, () -> stream.<Closeable>open(() -> {
                    awaitUninterrupted(answer);
                    return closed::countDown;
                }));
            }
            answer.countDown();
            check(closed.await(5, TimeUnit.SECONDS));
        });
        test("limit: a file of exactly the limit is sent, one byte more is not", () -> {
            byte[] data = new byte[Wire.MAX_REQUEST_BYTES + 5];
            for (int spare : new int[] {0, -1}) {
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                try (ExportStream stream = new ExportStream(CONNECTED)) {
                    boolean complete = stream.copy(new ByteArrayInputStream(data), data.length,
                            new DataOutputStream(out), data.length + spare, ALLOWED);
                    check(complete == (spare == 0));
                }
                // The first chunk fits either way. Each chunk has a 4-byte length.
                check(out.size() == 4 + Wire.MAX_REQUEST_BYTES + (spare == 0 ? 4 + 5 : 0));
            }
        });
        test("copy: early EOF is a read error even after complete chunks", () -> {
            byte[] data = {1, 2, 3};
            for (long length : new long[] {5, (1L << 32) + data.length}) {
                ByteArrayOutputStream out = new ByteArrayOutputStream();
                try (ExportStream stream = new ExportStream(CONNECTED)) {
                    fails(EOFException.class, () -> stream.copy(new ByteArrayInputStream(data),
                            length, new DataOutputStream(out), Long.MAX_VALUE, ALLOWED));
                }
                check(out.size() == Integer.BYTES + data.length);
            }
        });
        test("copy: empty files and streams of unknown length end normally", () -> {
            for (int size : new int[] {0, 3}) {
                try (ExportStream stream = new ExportStream(CONNECTED)) {
                    check(stream.copy(new ByteArrayInputStream(new byte[size]), size == 0 ? 0 : -1,
                            new DataOutputStream(OutputStream.nullOutputStream()), size, ALLOWED));
                }
            }
        });
        test("limit: a stream without an end stops", () -> {
            InputStream endless = new InputStream() {
                @Override
                public int read() {
                    return 0;
                }

                @Override
                public int read(byte[] bytes, int start, int count) {
                    return count;
                }
            };
            CountingOutput out = new CountingOutput();
            try (ExportStream stream = new ExportStream(CONNECTED)) {
                check(!stream.copy(endless, -1, new DataOutputStream(out), 10L << 20, ALLOWED));
            }
            check(out.mCount == (10L << 20) + 10 * 4);
        });
        test("errors: a provider failure is not a disconnect", () -> {
            try (ExportStream stream = new ExportStream(CONNECTED)) {
                IOException e = fails(IOException.class, () -> stream.call(() -> {
                    throw new IllegalStateException("private detail");
                }));
                check(!(e instanceof ExportStream.Disconnected));
                check(!e.getMessage().contains("private"));
                fails(RequestException.class, () -> stream.call(() -> {
                    throw new RequestException("locked");
                }));
            }
        });
        test("errors: a failed write cannot be followed by a reply", () -> {
            OutputStream broken = new OutputStream() {
                @Override
                public void write(int b) throws IOException {
                    throw new IOException("broken pipe");
                }
            };
            try (ExportStream stream = new ExportStream(CONNECTED)) {
                fails(ExportStream.Disconnected.class, () -> stream.copy(
                        new ByteArrayInputStream(new byte[1]), 1, new DataOutputStream(broken),
                        Long.MAX_VALUE, ALLOWED));
            }
        });
        test("lock: locking during a slow read withholds the bytes", () -> {
            boolean[] locked = {false};
            InputStream file = new InputStream() {
                @Override
                public int read() {
                    locked[0] = true;
                    return 7;
                }
            };
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            try (ExportStream stream = new ExportStream(CONNECTED)) {
                fails(RequestException.class, () -> stream.copy(file, -1, new DataOutputStream(out),
                        Long.MAX_VALUE, () -> {
                            if (locked[0]) {
                                throw new RequestException("locked");
                            }
                        }));
            }
            check(out.size() == 0);
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        // Stuck provider threads must not keep the process alive, so do not call exit on success.
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    /** Like a FUSE read, this ignores interruption. */
    private static final class Stuck extends InputStream {
        private final CountDownLatch mClosed;

        Stuck(CountDownLatch closed) {
            mClosed = closed;
        }

        @Override
        public int read() {
            sleepForever();
            return -1;
        }

        @Override
        public void close() {
            mClosed.countDown();
        }
    }

    private static final class CountingOutput extends OutputStream {
        private long mCount;

        @Override
        public void write(int b) {
            mCount++;
        }

        @Override
        public void write(byte[] bytes, int start, int count) {
            mCount += count;
        }
    }

    private static void sleepForever() {
        awaitUninterrupted(new CountDownLatch(1));
    }

    private static void awaitUninterrupted(CountDownLatch latch) {
        while (true) {
            try {
                latch.await();
                return;
            } catch (InterruptedException ignored) {
                // Keep waiting.
            }
        }
    }

    private interface Body {
        void run() throws Exception;
    }

    private static <T extends Throwable> T fails(Class<T> type, Body body) {
        try {
            body.run();
        } catch (Throwable t) {
            if (type.isInstance(t)) {
                return type.cast(t);
            }
            throw new AssertionError("expected " + type.getSimpleName(), t);
        }
        throw new AssertionError("expected " + type.getSimpleName());
    }

    /** Runs each test on its own thread, because the failure to catch here is one that hangs. */
    private static void test(String name, Body body) {
        sRun++;
        Throwable[] failure = {new AssertionError("still running after 10 seconds")};
        Thread thread = new Thread(() -> {
            try {
                body.run();
                failure[0] = null;
            } catch (Throwable t) {
                failure[0] = t;
            }
        });
        thread.setDaemon(true);
        thread.start();
        try {
            thread.join(10_000);
        } catch (InterruptedException e) {
            throw new AssertionError(e);
        }
        if (failure[0] == null) {
            System.out.println("ok   " + name);
        } else {
            sFailed++;
            System.out.println("FAIL " + name);
            failure[0].printStackTrace(System.out);
        }
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }
}
