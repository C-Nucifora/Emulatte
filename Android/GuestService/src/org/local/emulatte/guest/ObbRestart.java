package org.local.emulatte.guest;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.Arrays;
import java.util.function.LongConsumer;
import java.util.function.LongSupplier;
import java.util.function.Supplier;

/**
 * Decides whether the service must start again to reach other packages' expansion directories.
 * Android picks a process's storage view and groups when it starts the process, and a later grant
 * changes neither. It uses no Android classes, so the host tests can run it.
 */
final class ObbRestart {
    /**
     * The image runs a command that allows the service as an install source at about the moment
     * Android starts the service. This is room for that command on a slow first boot. The Mac cannot
     * connect until the wait ends.
     */
    static final long GRANT_WAIT_MILLIS = 10_000;
    private static final long POLL_MILLIS = 100;

    enum Grant { ALLOWED, UNSET, DENIED }

    private ObbRestart() {}

    /** Takes the text of /proc/self/status. */
    static boolean inGroup(String status, int gid) {
        return status.lines().filter(line -> line.startsWith("Groups:"))
                .flatMap(line -> Arrays.stream(line.substring("Groups:".length()).trim().split("\\s+")))
                .anyMatch(Integer.toString(gid)::equals);
    }

    /**
     * Waits for the grant and returns true if the process should now leave. The record holds the ID
     * of the last boot with a deliberate restart, so there is at most one per boot.
     */
    static boolean due(boolean held, Path record, String boot, Supplier<Grant> grant,
            LongSupplier elapsedMillis, LongConsumer sleep) throws IOException {
        if (held) {
            return false;
        }
        if (boot.isEmpty()) {
            throw new IOException("no boot ID");
        }
        try {
            if (Files.readString(record).equals(boot)) {
                return false;
            }
        } catch (NoSuchFileException first) {
            // No restart yet on this instance.
        }
        long deadline = elapsedMillis.getAsLong() + GRANT_WAIT_MILLIS;
        while (true) {
            Grant current = grant.get();
            if (current == Grant.ALLOWED) {
                break;
            }
            if (current == Grant.DENIED || elapsedMillis.getAsLong() >= deadline) {
                return false;
            }
            sleep.accept(POLL_MILLIS);
        }
        // Without a record on disk there must be no restart. It could then repeat forever.
        try (FileChannel file = FileChannel.open(record, StandardOpenOption.CREATE,
                StandardOpenOption.WRITE, StandardOpenOption.TRUNCATE_EXISTING)) {
            ByteBuffer text = ByteBuffer.wrap(boot.getBytes(StandardCharsets.UTF_8));
            while (text.hasRemaining()) {
                file.write(text);
            }
            file.force(true);
        }
        return true;
    }
}
