package org.local.emulatte.guest;

import java.io.ByteArrayOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.List;

/** Host-JVM regression tests for Wire. Run them with run.sh, which needs only a JDK. */
final class WireTest {
    private static final int MIB = 1 << 20;
    private static final Wire.AccessCheck ALLOWED = () -> {};

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("image.info: service features do not depend on image properties", () -> {
            equal(List.of("window-port"), Wire.imageFeatures(""));
            equal(List.of("window-port"), Wire.imageFeatures("   "));
        });
        test("image.info: keep every word including unknown ones", () ->
                equal(List.of("external-camera", "keyboard", "virtio-balloon", "future", "window-port"),
                        Wire.imageFeatures(" external-camera  keyboard virtio-balloon future ")));
        test("image.info: report the window port once", () ->
                equal(List.of("window-port"), Wire.imageFeatures("window-port")));
        test("request: fragmented UTF-8 frame leaves the body unread", () -> {
            String json = "{\"text\":\"hé 日本 😀\"}";
            Source in = new Source(join(frame(utf8(json)), utf8("BODY")), 1);
            equal(json, Wire.readRequest(in));
            equal("BODY", new String(in.readAllBytes(), StandardCharsets.UTF_8));
        });
        test("request: back-to-back frames stay separate", () -> {
            Source in = new Source(join(frame(utf8("{}")), frame(utf8("[1]"))));
            equal("{}", Wire.readRequest(in));
            equal("[1]", Wire.readRequest(in));
        });
        test("request: 1 byte and 1 MiB are accepted", () -> {
            equal("7", Wire.readRequest(new Source(frame(utf8("7")))));
            equal(MIB, Wire.readRequest(new Source(frame(filled(MIB)))).length());
        });
        test("request: bad lengths are rejected from the header alone", () -> {
            for (int length : new int[] {0, MIB + 1, Integer.MIN_VALUE, -1}) {
                Source in = new Source(join(header(length), utf8("BODY")));
                RequestException e =
                        fails(RequestException.class, () -> Wire.readRequest(in));
                check(e.getMessage().contains(" " + Integer.toUnsignedString(length) + " "),
                        "length missing from: " + e.getMessage());
                equal(Integer.BYTES, in.mPosition);
            }
        });
        test("request: disconnect at any point in a frame is EOF", () -> {
            byte[] whole = frame(utf8("{\"v\":1}"));
            for (int length = 0; length < whole.length; length++) {
                Source in = new Source(Arrays.copyOf(whole, length));
                fails(EOFException.class, () -> Wire.readRequest(in));
            }
        });
        test("request: malformed UTF-8 is rejected", () -> {
            byte[][] payloads = {
                {(byte) 0xff}, {(byte) 0xc3}, {(byte) 0xc0, (byte) 0x80},
                {(byte) 0xed, (byte) 0xa0, (byte) 0x80},
            };
            for (byte[] payload : payloads) {
                fails(RequestException.class,
                        () -> Wire.readRequest(new Source(frame(payload))));
            }
        });

        test("bounded replies count encoded bytes and reject overflow before sending", () -> {
            Wire.ReplyBuffer reply = new Wire.ReplyBuffer();
            byte[] body = utf8("日本");
            reply.write(body);
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            reply.send(out);
            check(Arrays.equals(frame(body), out.toByteArray()), "wrong frame");

            Wire.ReplyBuffer full = new Wire.ReplyBuffer();
            byte[] chunk = filled(MIB);
            for (int i = 0; i < 16; i++) {
                full.write(chunk);
            }
            fails(Wire.ReplyTooLarge.class, () -> full.write(0));
            fails(Wire.ReplyTooLarge.class, () -> full.write(body));
        });
        test("reply: length counts UTF-8 bytes and the frame is flushed", () -> {
            Sink out = new Sink();
            Wire.writeReply(out, "é😀");
            bytes(new byte[] {0, 0, 0, 6, (byte) 0xc3, (byte) 0xa9,
                (byte) 0xf0, (byte) 0x9f, (byte) 0x98, (byte) 0x80}, out.toByteArray());
            check(out.mFlushed, "reply was not flushed");
        });
        test("reply: the request cap does not apply", () -> {
            Sink out = new Sink();
            Wire.writeReply(out, "a".repeat(MIB + 1));
            bytes(frame(filled(MIB + 1)), out.toByteArray());
        });
        test("reply: short writes and retries share the original deadline", () -> {
            long[] clock = {100};
            Sink out = new Sink();
            Wire.writeTimedReply("é😀", 5_000, () -> clock[0], (data, offset, remaining) -> {
                equal(5_100, (int) clock[0] + remaining);
                clock[0] += 10;
                if (clock[0] == 110) {
                    return 0;
                }
                out.write(data, offset, 1);
                return 1;
            });
            bytes(frame(utf8("é😀")), out.toByteArray());
        });
        test("reply: a trickle of progress cannot renew the timeout", () -> {
            long[] clock = {0};
            Sink out = new Sink();
            fails(IOException.class, () -> Wire.writeTimedReply("hello", 5_000, () -> clock[0],
                    (data, offset, remaining) -> {
                        clock[0] += 1_000;
                        out.write(data, offset, 1);
                        return 1;
                    }));
            equal(5, out.size());
        });

        test("copy: short reads deliver the exact length and no more", () -> {
            Source in = new Source(utf8("0123456789NEXT"), 3);
            Sink out = new Sink();
            Wire.copyExactly(in, out, 10, ALLOWED);
            equal("0123456789", out.toString(StandardCharsets.UTF_8));
            equal(10, in.mPosition);
        });
        test("copy: zero length touches neither stream", () -> {
            Source in = new Source(utf8("NEXT"));
            Sink out = new Sink();
            Wire.copyExactly(in, out, 0, ALLOWED);
            equal(0, in.mReads);
            equal(0, out.mWrites);
        });
        test("copy: data streams in chunks of at most 1 MiB", () -> {
            byte[] data = new byte[2 * MIB + 7];
            for (int i = 0; i < data.length; i++) {
                data[i] = (byte) (i % 251);
            }
            Source in = new Source(data);
            Sink out = new Sink();
            in.mBeforeRead = () -> equal(in.mPosition, out.size());
            Wire.copyExactly(in, out, data.length, ALLOWED);
            bytes(data, out.toByteArray());
            equal(MIB, out.mLargestWrite);
            equal(3, out.mWrites);
        });
        test("copy: disconnect keeps the prefix and reports missing bytes", () -> {
            // The second size does not fit in an int, so truncated arithmetic fails here.
            for (long size : new long[] {8, (1L << 32) + 5}) {
                Source in = new Source(utf8("abc"), 2);
                Sink out = new Sink();
                EOFException e = fails(EOFException.class,
                        () -> Wire.copyExactly(in, out, size, ALLOWED));
                check(e.getMessage().contains(" " + (size - 3) + " "),
                        "missing count absent from: " + e.getMessage());
                equal("abc", out.toString(StandardCharsets.UTF_8));
            }
        });
        test("copy: read failure is passed on after the prefix", () -> {
            IOException reset = new IOException("reset");
            Source in = new Source(utf8("abcdef"), 2);
            Sink out = new Sink();
            in.mBeforeRead = () -> {
                if (in.mPosition == 4) {
                    throw reset;
                }
            };
            check(fails(IOException.class, () -> Wire.copyExactly(in, out, 6, ALLOWED)) == reset,
                    "the original failure was replaced");
            equal("abcd", out.toString(StandardCharsets.UTF_8));
        });
        test("copy: write failure stops reading", () -> {
            IOException full = new IOException("full");
            Source in = new Source(utf8("abcdef"), 2);
            OutputStream out = new OutputStream() {
                @Override
                public void write(int b) throws IOException {
                    throw full;
                }
            };
            check(fails(IOException.class, () -> Wire.copyExactly(in, out, 6, ALLOWED)) == full,
                    "the original failure was replaced");
            equal(2, in.mPosition);
        });

        test("cancel: denied before the transfer reads nothing", () -> {
            RequestException locked = new RequestException("locked");
            Source in = new Source(utf8("abc"));
            Sink out = new Sink();
            check(fails(RequestException.class, () -> Wire.copyExactly(in, out, 3, () -> {
                throw locked;
            })) == locked, "the original failure was replaced");
            equal(0, in.mReads);
            equal(0, out.mWrites);
        });
        test("cancel: access lost during a read discards that chunk", () -> {
            Source in = new Source(utf8("abcdef"), 2);
            Sink out = new Sink();
            fails(RequestException.class, () -> Wire.copyExactly(in, out, 6, () -> {
                if (in.mPosition == 4) {
                    throw new RequestException("locked");
                }
            }));
            equal("ab", out.toString(StandardCharsets.UTF_8));
        });
        test("cancel: access lost during a write stops the next read", () -> {
            Source in = new Source(utf8("abcdef"), 2);
            Sink out = new Sink();
            fails(RequestException.class, () -> Wire.copyExactly(in, out, 6, () -> {
                if (out.size() == 2) {
                    throw new RequestException("locked");
                }
            }));
            equal(2, in.mPosition);
            equal("ab", out.toString(StandardCharsets.UTF_8));
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    /** Hands out at most mLimit bytes per read, as a socket does, then reports EOF. */
    private static final class Source extends InputStream {
        private final byte[] mData;
        private final int mLimit;
        private IoAction mBeforeRead = () -> {};
        private int mPosition;
        private int mReads;

        Source(byte[] data) {
            this(data, Integer.MAX_VALUE);
        }

        Source(byte[] data, int limit) {
            mData = data;
            mLimit = limit;
        }

        @Override
        public int read() throws IOException {
            byte[] one = new byte[1];
            return read(one, 0, 1) < 0 ? -1 : one[0] & 0xff;
        }

        @Override
        public int read(byte[] buffer, int offset, int length) throws IOException {
            mBeforeRead.run();
            mReads++;
            if (length == 0) {
                return 0;
            }
            int count = Math.min(Math.min(length, mLimit), mData.length - mPosition);
            if (count == 0) {
                return -1;
            }
            System.arraycopy(mData, mPosition, buffer, offset, count);
            mPosition += count;
            return count;
        }
    }

    private static final class Sink extends ByteArrayOutputStream {
        private int mWrites;
        private int mLargestWrite;
        private boolean mFlushed;

        @Override
        public synchronized void write(byte[] data, int offset, int length) {
            super.write(data, offset, length);
            mWrites++;
            mLargestWrite = Math.max(mLargestWrite, length);
            mFlushed = false;
        }

        @Override
        public void flush() {
            mFlushed = true;
        }
    }

    private interface IoAction {
        void run() throws IOException;
    }

    private interface Body {
        void run() throws Exception;
    }

    private static void test(String name, Body body) {
        sRun++;
        try {
            body.run();
            System.out.println("ok   " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL " + name + ": " + t);
        }
    }

    private static <T extends Exception> T fails(Class<T> type, Body body) {
        try {
            body.run();
        } catch (Exception e) {
            if (type.isInstance(e)) {
                return type.cast(e);
            }
            throw new AssertionError("expected " + type.getSimpleName() + ", got " + e, e);
        }
        throw new AssertionError("expected " + type.getSimpleName());
    }

    private static void check(boolean condition, String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void equal(Object expected, Object actual) {
        check(expected.equals(actual), "expected " + expected + ", got " + actual);
    }

    private static void bytes(byte[] expected, byte[] actual) {
        int at = Arrays.mismatch(expected, actual);
        check(at < 0, "bytes differ at " + at + ", lengths "
                + expected.length + " and " + actual.length);
    }

    private static byte[] utf8(String text) {
        return text.getBytes(StandardCharsets.UTF_8);
    }

    private static byte[] filled(int length) {
        byte[] data = new byte[length];
        Arrays.fill(data, (byte) 'a');
        return data;
    }

    private static byte[] header(int length) {
        return ByteBuffer.allocate(Integer.BYTES).putInt(length).array();
    }

    private static byte[] frame(byte[] payload) {
        return join(header(payload.length), payload);
    }

    private static byte[] join(byte[] first, byte[] second) {
        return ByteBuffer.allocate(first.length + second.length).put(first).put(second).array();
    }
}
