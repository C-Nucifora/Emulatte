package org.local.emulatte.logreader;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;

final class LogSliceTest {
    private static byte[] packet(int buffer, int uid, String text) {
        byte[] payload = ("\4Test\0" + text + "\0").getBytes(StandardCharsets.UTF_8);
        return ByteBuffer.allocate(28 + payload.length).order(ByteOrder.LITTLE_ENDIAN)
                .putShort((short) payload.length).putShort((short) 28)
                .putInt(42).putInt(43).putInt(1000).putInt(123_000_000)
                .putInt(buffer).putInt(uid).put(payload).array();
    }

    private static void add(LogSlice log, byte[] packet) throws IOException {
        log.add(packet, packet.length, 10001, 1_000_123);
    }

    public static void main(String[] args) throws IOException {
        LogSlice log = new LogSlice();
        byte[] stale = packet(3, 1000, "stale");
        log.add(stale, stale.length, 10001, 1_000_124);
        add(log, packet(0, 10001, "own UID after denial"));
        add(log, packet(1, 1000, "radio"));
        add(log, packet(2, 1000, "events"));
        add(log, packet(5, 1000, "security"));
        if (log.bytes().length != 0) {
            throw new AssertionError("Unexpected records");
        }
        add(log, packet(4, 1000, "first\nsecond café"));
        String line = new String(log.bytes(), StandardCharsets.UTF_8);
        if (!line.equals("1970-01-01T00:16:40.123Z crash 42 43 I Test: first second café\n")) {
            throw new AssertionError(line);
        }
        for (int i = 0; i < 200; i++) {
            add(log, packet(0, 1000, "a".repeat(4000)));
        }
        add(log, packet(3, 1000, "last"));
        byte[] bytes = log.bytes();
        String tail = new String(bytes, StandardCharsets.UTF_8);
        if (bytes.length > 512 * 1024 || bytes.length < 508 * 1024
                || !tail.startsWith("1970-01-01T00:16:40.123Z main ") || !tail.endsWith("last\n")
                || tail.contains("first")) {
            throw new AssertionError("Expected complete recent lines");
        }
        try {
            log.add(stale, stale.length - 1, 10001, 0);
            throw new AssertionError("Truncated log record");
        } catch (IOException expected) {
            System.out.println("Android log slice passed");
        }
    }
}
