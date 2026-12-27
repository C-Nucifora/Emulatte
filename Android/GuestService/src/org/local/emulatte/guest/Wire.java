package org.local.emulatte.guest;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.function.LongConsumer;
import java.util.function.LongSupplier;

/** Wire format v1: a big-endian uint32 length, then that many bytes of UTF-8 JSON. */
final class Wire {
    /** Rejects a corrupt length before allocating for it. APK bytes are not part of the frame. */
    static final int MAX_REQUEST_BYTES = 1 << 20;

    /** The Mac also moves files in 1 MiB chunks. Each transfer has just one buffer. */
    private static final int COPY_BUFFER_BYTES = 1 << 20;

    private Wire() {}

    static List<String> imageFeatures(String property) {
        String words = property.trim();
        List<String> features = new ArrayList<>();
        if (!words.isEmpty()) {
            features.addAll(List.of(words.split("\\s+")));
        }
        // This describes the installed service, even on an image with an older property.
        if (!features.contains(GuestAccess.FEATURE)) {
            features.add(GuestAccess.FEATURE);
        }
        return features;
    }

    static String readRequest(InputStream in) throws IOException, RequestException {
        DataInputStream data = new DataInputStream(in);
        long length = Integer.toUnsignedLong(data.readInt());
        if (length == 0 || length > MAX_REQUEST_BYTES) {
            throw new RequestException(
                    "request length " + length + " is outside 1.." + MAX_REQUEST_BYTES);
        }
        byte[] payload = new byte[(int) length];
        data.readFully(payload);
        try {
            return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(payload)).toString();
        } catch (CharacterCodingException e) {
            throw new RequestException("request is not valid UTF-8");
        }
    }

    static void writeReply(OutputStream out, String json) throws IOException {
        out.write(frame(json));
        out.flush();
    }

    static byte[] frame(String json) {
        byte[] payload = json.getBytes(StandardCharsets.UTF_8);
        return ByteBuffer.allocate(Integer.BYTES + payload.length)
                .putInt(payload.length)
                .put(payload)
                .array();
    }

    @FunctionalInterface
    interface TimedWrite {
        int write(byte[] frame, int offset, int remainingMillis) throws IOException;
    }

    static void writeTimedReply(String json, int timeoutMillis, LongSupplier elapsedMillis,
            TimedWrite writer) throws IOException {
        byte[] frame = frame(json);
        long deadline = elapsedMillis.getAsLong() + timeoutMillis;
        int offset = 0;
        while (offset < frame.length) {
            long remaining = deadline - elapsedMillis.getAsLong();
            if (remaining <= 0) {
                throw new IOException("watch write timed out");
            }
            offset += writer.write(frame, offset, (int) remaining);
        }
    }

    static final class ReplyTooLarge extends IOException {
        private static final long serialVersionUID = 1L;
    }

    /** Keep one frame of encoded bytes while enumerating app-controlled lists. */
    static final class ReplyBuffer extends OutputStream {
        private final ByteArrayOutputStream mBytes = new ByteArrayOutputStream();

        @Override
        public void write(int value) throws ReplyTooLarge {
            if (mBytes.size() == GuestLimits.REPLY_BYTES) {
                throw new ReplyTooLarge();
            }
            mBytes.write(value);
        }

        @Override
        public void write(byte[] bytes, int offset, int length) throws ReplyTooLarge {
            if (length > GuestLimits.REPLY_BYTES - mBytes.size()) {
                throw new ReplyTooLarge();
            }
            mBytes.write(bytes, offset, length);
        }

        void send(OutputStream out) throws IOException {
            new DataOutputStream(out).writeInt(mBytes.size());
            mBytes.writeTo(out);
            out.flush();
        }
    }

    @FunctionalInterface
    interface AccessCheck {
        void check() throws RequestException;
    }

    static void copyExactly(InputStream in, OutputStream out, long count, AccessCheck access)
            throws IOException, RequestException {
        copyExactly(in, out, count, access, bytes -> {});
    }

    static void copyExactly(InputStream in, OutputStream out, long count, AccessCheck access,
            LongConsumer written) throws IOException, RequestException {
        byte[] buffer = new byte[(int) Math.min(COPY_BUFFER_BYTES, count)];
        long remaining = count;
        while (remaining > 0) {
            access.check();
            int read = in.read(buffer, 0, (int) Math.min(buffer.length, remaining));
            if (read < 0) {
                throw new EOFException("connection closed with " + remaining + " bytes missing");
            }
            // An unlock check can go stale while the sender is blocked.
            access.check();
            out.write(buffer, 0, read);
            written.accept(read);
            remaining -= read;
        }
    }
}
