package org.local.emulatte.guest;

import java.io.IOException;
import java.io.InputStream;
import java.nio.channels.Channels;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.DirectoryIteratorException;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.nio.file.SecureDirectoryStream;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.BasicFileAttributeView;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.regex.Pattern;

/** File operations in one installed package's expansion directory. */
final class ObbFiles {
    private static final int NAME_MAX_BYTES = 255;
    private static final Pattern TEMPORARY =
            Pattern.compile("\\.[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\.tmp");
    /** Temporary files that a transfer in this process still owns. */
    private static final Set<String> RECEIVING = ConcurrentHashMap.newKeySet();

    // Reinstalls can reuse the UID. Updates keep both the UID and the first install time.
    record Owner(int uid, long installed, long versionCode, long updated) {
        void requireSame(Owner current) throws RequestException {
            if (!equals(current)) {
                throw changed();
            }
        }

        void requireVersion(long expected) throws RequestException {
            if (versionCode != expected) {
                throw changed();
            }
        }

        // Android can replace an APK without changing the version code.
        void requireUpdate(long expected) throws RequestException {
            if (updated != expected) {
                throw changed();
            }
        }

        private static RequestException changed() {
            return new RequestException("The app changed during the request.", "app_changed");
        }
    }

    @FunctionalInterface
    interface EntryWriter {
        void write(String name, long size) throws IOException;
    }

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

    /**
     * Refuses a package if the root already has its directory under another spelling. The root also
     * shows the directories of apps that Android hides from this service.
     */
    static void refuseSharedDirectory(Path root, String packageName)
            throws IOException, RequestException {
        List<String> names = new ArrayList<>();
        try (DirectoryStream<Path> directories = Files.newDirectoryStream(root)) {
            for (Path directory : directories) {
                names.add(directory.getFileName().toString());
            }
        } catch (DirectoryIteratorException e) {
            throw e.getCause();
        }
        ManageRules.refuseSharedStorage(packageName, names);
    }

    // The installer mount supplies the OBB root. Open the package beneath it without
    // following links. Use that descriptor for every child lookup, including cleanup.
    private static SecureDirectoryStream<Path> open(Path directory) throws IOException {
        try (DirectoryStream<Path> root = Files.newDirectoryStream(directory.getParent())) {
            if (!(root instanceof SecureDirectoryStream<Path> secure)) {
                throw new IOException("Expansion storage needs relative file operations");
            }
            Path name = directory.getFileName();
            if (!attributes(secure, name).isDirectory()) {
                throw new IOException("Invalid expansion directory");
            }
            return secure.newDirectoryStream(name, LinkOption.NOFOLLOW_LINKS);
        }
    }

    private static BasicFileAttributes attributes(SecureDirectoryStream<Path> dir, Path name)
            throws IOException {
        return dir.getFileAttributeView(name, BasicFileAttributeView.class, LinkOption.NOFOLLOW_LINKS)
                .readAttributes();
    }

    /** What new files may use without going below the reserve. Never negative. */
    static long room(Path directory, long reserve) {
        return Math.max(0, directory.toFile().getUsableSpace() - reserve);
    }

    /** st_blocks counts 512-byte units even on a filesystem with larger blocks. */
    static long replacementCredit(long size, long blocks, long links) {
        if (links != 1 || blocks <= 0) {
            return 0;
        }
        return blocks > size / 512 ? size : blocks * 512;
    }

    /**
     * A restart or a crash stops a transfer before it can delete its temporary file. Only this
     * service makes these names, so one that no transfer owns is left over.
     */
    private static void removeAbandoned(SecureDirectoryStream<Path> dir, Path leaf)
            throws IOException {
        String name = leaf.toString();
        if (!TEMPORARY.matcher(name).matches() || RECEIVING.contains(name)) {
            return;
        }
        try {
            if (attributes(dir, leaf).isRegularFile()) {
                dir.deleteFile(leaf);
            }
        } catch (NoSuchFileException gone) {
            // Its transfer ended, or another request removed it.
        }
    }

    static void list(Path directory, EntryWriter writer) throws IOException {
        try (SecureDirectoryStream<Path> dir = open(directory)) {
            for (Path child : dir) {
                Path leaf = child.getFileName();
                removeAbandoned(dir, leaf);
                String name = leaf.toString();
                if (!validName(name) || !leaf.equals(Path.of(name))) {
                    continue;
                }
                BasicFileAttributes info;
                try {
                    info = attributes(dir, leaf);
                } catch (NoSuchFileException gone) {
                    continue;
                }
                if (info.isRegularFile()) {
                    writer.write(name, info.size());
                }
            }
        } catch (NoSuchFileException gone) {
            // The app may not have an expansion directory yet.
        }
    }

    static void remove(Path target, Wire.AccessCheck beforeDelete)
            throws IOException, RequestException {
        try (SecureDirectoryStream<Path> dir = open(target.getParent())) {
            Path name = target.getFileName();
            if (attributes(dir, name).isRegularFile()) {
                beforeDelete.check();
                dir.deleteFile(name);
                return;
            }
        } catch (NoSuchFileException gone) {
            // A missing directory and a missing file have the same reply.
        }
        throw new RequestException("No such expansion file.");
    }

    static void receive(Path target, InputStream in, long size, long reserve,
            Wire.AccessCheck access, Wire.AccessCheck verify, Wire.AccessCheck connected)
            throws IOException, RequestException {
        if (size < 0) {
            throw new RequestException("size must be non-negative");
        }
        Path directory = target.getParent();
        access.check();
        try (SecureDirectoryStream<Path> dir = open(directory)) {
            for (Path child : dir) {
                removeAbandoned(dir, child.getFileName());
            }
            if (size > room(directory, reserve)) {
                throw new RequestException("Not enough free space for the expansion file.");
            }
            Path temp = Path.of("." + UUID.randomUUID() + ".tmp");
            RECEIVING.add(temp.toString());
            try {
                write(dir, target, temp, in, size, access, verify, connected);
            } finally {
                RECEIVING.remove(temp.toString());
            }
        }
    }

    private static void write(SecureDirectoryStream<Path> dir, Path target, Path temp,
            InputStream in, long size, Wire.AccessCheck access, Wire.AccessCheck verify,
            Wire.AccessCheck connected) throws IOException, RequestException {
        Path directory = target.getParent();
        // CREATE_NEW lets the file inherit vold's package ACL. A private 0600
        // temporary file would prevent the game from reading the result.
        var channel = dir.newByteChannel(temp,
                Set.of(StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE));
        boolean published = false;
        try (channel) {
            Object key = attributes(dir, temp).fileKey();
            Wire.copyExactly(in, Channels.newOutputStream(channel), size, access);
            ((FileChannel) channel).force(true);
            access.check();
            verify.check();
            BasicFileAttributes current = Files.readAttributes(directory,
                    BasicFileAttributes.class, LinkOption.NOFOLLOW_LINKS);
            Object opened = dir.getFileAttributeView(BasicFileAttributeView.class)
                    .readAttributes().fileKey();
            if (!opened.equals(current.fileKey()) || !key.equals(attributes(dir, temp).fileKey())) {
                throw new RequestException("The expansion changed during the transfer.");
            }
            // The sender can cancel during the package or file checks.
            connected.check();
            dir.move(temp, dir, target.getFileName());
            published = true;
        } finally {
            if (!published) {
                try {
                    dir.deleteFile(temp);
                } catch (NoSuchFileException gone) {
                    // The package or its temporary file was removed during transfer.
                }
            }
        }
    }
}
