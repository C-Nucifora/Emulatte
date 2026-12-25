package org.local.emulatte.logreader;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayDeque;
import java.util.regex.Pattern;

/** One logd packet per record. See Android 17's liblog/include/log/log_read.h. */
final class LogSlice {
    static final int MAX_BYTES = 512 * 1024;
    static final int PACKET_BYTES = 5 * 1024;
    private static final int HEADER_BYTES = 28;
    private static final Pattern BREAKS = Pattern.compile("[\\p{Cc}\\p{Zl}\\p{Zp}]");
    private final ArrayDeque<byte[]> mLines = new ArrayDeque<>();
    private int mBytes;

    void add(byte[] packet, int count, int ownUid, long since) throws IOException {
        ByteBuffer header = ByteBuffer.wrap(packet, 0, count).order(ByteOrder.LITTLE_ENDIAN);
        if (count < HEADER_BYTES || Short.toUnsignedInt(header.getShort()) != count - HEADER_BYTES
                || header.getShort() != HEADER_BYTES) {
            throw new IOException("Invalid log header");
        }
        int pid = header.getInt();
        int tid = header.getInt();
        long seconds = Integer.toUnsignedLong(header.getInt());
        int nanos = header.getInt();
        String buffer = switch (header.getInt()) {
            case 0 -> "main";
            case 3 -> "system";
            case 4 -> "crash";
            default -> null;
        };
        // After a refusal logd can still send the reader's own messages.
        if (header.getInt() == ownUid || buffer == null || count < HEADER_BYTES + 3
                || nanos < 0 || nanos >= 1_000_000_000 || seconds * 1000 + nanos / 1_000_000 < since) {
            return;
        }
        int priority = packet[HEADER_BYTES];
        int tag = HEADER_BYTES + 1;
        int end = tag;
        while (end < count && packet[end] != 0) {
            end++;
        }
        if (end == count || priority < 2 || priority > 7) {
            return;
        }
        String name = new String(packet, tag, end - tag, StandardCharsets.UTF_8);
        int start = end + 1;
        if (count > start && packet[count - 1] == 0) {
            count--;
        }
        String message = new String(packet, start, count - start, StandardCharsets.UTF_8);
        // Keep multiline messages together so a secret label can exclude the whole entry.
        String text = Instant.ofEpochSecond(seconds, nanos) + " " + buffer + " " + pid + " "
                + tid + " " + "VDIWEF".charAt(priority - 2) + " " + name + ": " + message;
        byte[] line = (BREAKS.matcher(text).replaceAll(" ") + "\n")
                .getBytes(StandardCharsets.UTF_8);
        while (mBytes + line.length > MAX_BYTES) {
            mBytes -= mLines.removeFirst().length;
        }
        mLines.addLast(line);
        mBytes += line.length;
    }

    byte[] bytes() {
        ByteArrayOutputStream result = new ByteArrayOutputStream(mBytes);
        for (byte[] line : mLines) {
            result.write(line, 0, line.length);
        }
        return result.toByteArray();
    }
}
