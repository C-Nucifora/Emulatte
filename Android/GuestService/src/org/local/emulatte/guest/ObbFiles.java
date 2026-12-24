package org.local.emulatte.guest;

import java.io.IOException;
import java.io.InputStream;
import java.nio.channels.Channels;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

/** File operations in one installed package's expansion directory. */
final class ObbFiles {
    private static final int NAME_MAX_BYTES = 255;

    record Entry(String name, long size) {}

    private ObbFiles() {}

    static boolean validName(String name) {
        return name.length() > 4 && name.length() <= NAME_MAX_BYTES
                && name.endsWith(".obb") && name.indexOf('/') < 0
                && name.indexOf('\\') < 0 && name.indexOf('\0') < 0
                && StandardCharsets.UTF_8.newEncoder().canEncode(name)
                && name.getBytes(StandardCharsets.UTF_8).length <= NAME_MAX_BYTES;
    }

    static Path destination(Path directory, String name) throws RequestException {
        if (!validName(name)) {
            throw new RequestException("name must be a single .obb file name of at most 255 UTF-8 bytes");
        }
        return directory.resolve(name);
    }

    static List<Entry> list(Path directory) throws IOException {
        List<Entry> files = new ArrayList<>();
        if (Files.notExists(directory, LinkOption.NOFOLLOW_LINKS)) {
            return files;
        }
        try (DirectoryStream<Path> children = Files.newDirectoryStream(directory)) {
            for (Path child : children) {
                String name = child.getFileName().toString();
                if (validName(name)) {
                    BasicFileAttributes info = Files.readAttributes(child,
                            BasicFileAttributes.class, LinkOption.NOFOLLOW_LINKS);
                    if (info.isRegularFile()) {
                        files.add(new Entry(name, info.size()));
                    }
                }
            }
        }
        return files;
    }

    static void remove(Path target) throws IOException, RequestException {
        if (!Files.isRegularFile(target, LinkOption.NOFOLLOW_LINKS)) {
            throw new RequestException("No such expansion file.");
        }
        Files.delete(target);
    }

    static void receive(Path target, InputStream in, long size, Wire.AccessCheck access,
            Wire.AccessCheck beforeRename) throws IOException, RequestException {
        if (size < 0) {
            throw new RequestException("size must be non-negative");
        }
        Path directory = target.getParent();
        if (size > directory.toFile().getUsableSpace()) {
            throw new RequestException("Not enough free space for the expansion file.");
        }
        access.check();
        Path temp = directory.resolve("." + UUID.randomUUID() + ".tmp");
        // CREATE_NEW opens the file once and lets it inherit vold's package ACL.
        FileChannel file = FileChannel.open(temp, StandardOpenOption.CREATE_NEW,
                StandardOpenOption.WRITE);
        boolean published = false;
        try {
            try (file) {
                Wire.copyExactly(in, Channels.newOutputStream(file), size, access);
                file.force(true);
            }
            beforeRename.check();
            access.check();
            Files.move(temp, target, StandardCopyOption.ATOMIC_MOVE,
                    StandardCopyOption.REPLACE_EXISTING);
            published = true;
        } finally {
            if (!published) {
                Files.deleteIfExists(temp);
            }
        }
    }
}
