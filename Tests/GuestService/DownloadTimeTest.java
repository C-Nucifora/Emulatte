package org.local.emulatte.guest;

import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.FileTime;

final class DownloadTimeTest {
    private static void check(boolean condition) {
        if (!condition) throw new AssertionError();
    }

    public static void main(String[] args) throws Exception {
        long now = 1_800_000_000_000L;
        for (Object bad : new Object[] {null, new Object(), true, "1234", 1.0, 2.5,
                -1, Long.MIN_VALUE, now + 1, Long.MAX_VALUE}) {
            check(DownloadTime.parse(bad, now) == null);
        }
        check(DownloadTime.parse(0, now).toMillis() == 0);
        check(DownloadTime.parse(123, now).toMillis() == 123);
        check(DownloadTime.parse(now, now).toMillis() == now);

        Path root = Path.of(args[0]);
        Path downloads = Files.createDirectory(root.resolve("Download"));
        String staging = "test-uuid.png";
        String leaf = ".pending-1900000000-" + staging;
        Path pending = Files.writeString(downloads.resolve(leaf), "unchanged");
        FileTime old = DownloadTime.parse(1_577_836_800_123L, now);
        DownloadTime.apply(downloads, pending, staging, old);
        Path saved = Files.move(pending, downloads.resolve("photo.png"));
        check(Files.getLastModifiedTime(saved).equals(old));
        check(Files.readString(saved).equals("unchanged"));

        FileTime epoch = DownloadTime.parse(0, now);
        Path other = Files.createFile(root.resolve(leaf));
        FileTime original = Files.getLastModifiedTime(other);
        DownloadTime.apply(downloads, other, staging, epoch);
        check(Files.getLastModifiedTime(other).equals(original));
        DownloadTime.apply(downloads, saved, staging, epoch);
        check(Files.getLastModifiedTime(saved).equals(old));
        Files.createSymbolicLink(pending, other.toAbsolutePath());
        DownloadTime.apply(downloads, pending, staging, epoch);
        check(Files.getLastModifiedTime(other).equals(original));
        Files.delete(pending);
        Files.createFile(pending);
        DownloadTime.apply(downloads, pending, "different.png", epoch);
        check(!Files.getLastModifiedTime(pending).equals(epoch));
        DownloadTime.apply(downloads, pending, staging, epoch);
        check(Files.getLastModifiedTime(pending).equals(epoch));
        System.out.println("pass: optional modification time on our own pending download");
    }
}
