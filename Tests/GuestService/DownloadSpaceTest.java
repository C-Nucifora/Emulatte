package org.local.emulatte.guest;

import java.io.ByteArrayInputStream;
import java.io.OutputStream;
import java.nio.file.Files;
import java.nio.file.Path;

final class DownloadSpaceTest {
    private static void refused(long size, long usable, long reserve) throws Exception {
        try (DownloadSpace claim = DownloadSpace.claim(size, () -> usable, reserve)) {
            throw new AssertionError("unexpected claim " + claim);
        } catch (RequestException expected) {
            // No claim made.
        }
    }

    public static void main(String[] args) throws Exception {
        refused(901, 1_000, 100);
        refused(Long.MAX_VALUE, Long.MAX_VALUE, 1);
        refused(1, 50, 100);
        long[] free = {1_000};
        try (DownloadSpace first = DownloadSpace.claim(700, () -> free[0], 100)) {
            refused(201, free[0], 100);
            Wire.copyExactly(new ByteArrayInputStream(new byte[400]), OutputStream.nullOutputStream(),
                    400, first::check, first::written);
            free[0] -= 400;
            refused(201, free[0], 100);
            try (DownloadSpace second = DownloadSpace.claim(200, () -> free[0], 100)) {
                second.check();
                refused(1, free[0], 100);
            }
            free[0] = 399;
            try {
                first.check();
                throw new AssertionError("other writes consumed the reserve");
            } catch (RequestException expected) {
                // A failed transfer must release its unwritten bytes.
            }
        }
        try (DownloadSpace complete = DownloadSpace.claim(900, () -> 1_000, 100)) {
            complete.written(900);
        }
        try (DownloadSpace empty = DownloadSpace.claim(0, () -> 100, 100)) {
            empty.check();
        }
        System.out.println("pass: Downloads reserve, concurrent writes and cancellation");

        Path root = Files.createTempDirectory(Path.of(args[0]), "downloads");
        Path first = Files.createDirectory(root.resolve("first"));
        Path second = Files.createDirectory(root.resolve("second"));
        // The primary can change both before a retry and while MediaProvider creates the row.
        Path[] primary = {root.resolve("missing")};
        int[] attempts = {0};
        StorageRoot.Pending<String> created = StorageRoot.insert(() -> primary[0].toFile(), () -> {
            if (++attempts[0] == 1) {
                throw new IllegalArgumentException("not attached");
            }
            primary[0] = first;
            return "row";
        }, delay -> primary[0] = attempts[0] == 0 ? first : second);
        if (attempts[0] != 2 || !created.item().equals("row")) {
            throw new AssertionError("wrong insert attempt");
        }
        created.volume().requirePrimary(second.toFile());
        try {
            created.volume().requirePrimary(primary[0].toFile());
            throw new AssertionError("the primary changed during the insert");
        } catch (RequestException expected) {
            // Reject the row before copying or publishing it.
        }
        System.out.println("pass: Downloads use the primary volume from the successful attempt");
    }
}
