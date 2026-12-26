package org.local.emulatte.guest;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.attribute.FileTime;
import java.util.regex.Pattern;

/** Optional host mtime. MediaProvider reads it from disk when the pending row is published. */
final class DownloadTime {
    private DownloadTime() {}

    static FileTime parse(Object value, long now) {
        if (!(value instanceof Integer || value instanceof Long)) return null;
        long millis = ((Number) value).longValue();
        return millis >= 0 && millis <= now ? FileTime.fromMillis(millis) : null;
    }

    static void apply(Path downloads, Path file, String stagingName, FileTime modified)
            throws IOException {
        // Match MediaProvider's .pending-<expiry>-<random name>, never a host-supplied path.
        if (downloads.equals(file.getParent())
                && file.getFileName().toString().matches("\\.pending-[0-9]+-" + Pattern.quote(stagingName))
                && Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS)) {
            Files.setAttribute(file, "basic:lastModifiedTime", modified, LinkOption.NOFOLLOW_LINKS);
        }
    }
}
