package org.local.emulatte.guest;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.function.LongConsumer;
import java.util.function.Supplier;

/** A previous primary volume can stay writable. A new one can mount at the same path. */
record StorageRoot(Path path, Object key) {
    static StorageRoot read(File root) throws IOException {
        Path path = root.toPath();
        return new StorageRoot(path, Files.readAttributes(path, BasicFileAttributes.class).fileKey());
    }

    record Pending<T>(StorageRoot volume, T item) {}

    /** Match the row to the primary volume at the start of the successful insert attempt. */
    static <T> Pending<T> insert(Supplier<File> primary, Supplier<T> insert, LongConsumer sleep) {
        return StorageWait.retry(() -> {
            StorageRoot volume;
            try {
                volume = read(primary.get());
            } catch (IOException e) {
                // The primary directory can also be missing while shared storage mounts.
                throw new IllegalArgumentException("Primary storage is not ready.", e);
            }
            return new Pending<>(volume, insert.get());
        }, sleep);
    }

    /** Android lists the primary volume first. */
    void requirePrimary(File... roots) throws RequestException {
        if (roots.length != 0 && path.equals(roots[0].toPath()) && key != null) {
            try {
                if (equals(read(roots[0]))) {
                    return;
                }
            } catch (IOException ignored) {
                // A detached volume may no longer have a directory here.
            }
        }
        throw new RequestException("Android storage changed during the request.");
    }
}
