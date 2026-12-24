package org.local.emulatte.guest;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;

/** Wire format v1: a big-endian uint32 length, then that many bytes of UTF-8 JSON. */
final class Wire {
    /** Rejects a corrupt length before allocating for it. APK bytes are not part of the frame. */
    static final int MAX_REQUEST_BYTES = 1 << 20;

    private static final int COPY_BUFFER_BYTES = 1 << 20;

    private Wire() {}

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
        byte[] payload = json.getBytes(StandardCharsets.UTF_8);
        byte[] frame = ByteBuffer.allocate(Integer.BYTES + payload.length)
                .putInt(payload.length)
                .put(payload)
                .array();
        out.write(frame);
        out.flush();
    }

    @FunctionalInterface
    interface AccessCheck {
        void check() throws RequestException;
    }

    static void copyExactly(InputStream in, OutputStream out, long count, AccessCheck access)
            throws IOException, RequestException {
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
            remaining -= read;
        }
    }
}
