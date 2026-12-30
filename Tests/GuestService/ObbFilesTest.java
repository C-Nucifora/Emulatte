package org.local.emulatte.guest;

import java.io.ByteArrayInputStream;
import java.io.EOFException;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

/** Exercises the same file operations as the service in an empty host directory. */
final class ObbFilesTest {
    private static final Wire.AccessCheck ALLOW = () -> {};
    private static final String NAME = "main.12.org.example.game.obb";

    public static void main(String[] args) throws Exception {
        Path directory = Files.createTempDirectory(Path.of(args[0]), "obb");
        Path target = ObbFiles.destination(directory, NAME);
        Arguments.packageName("org.example.game");
        for (String name : List.of("", ".", "..", "/game.obb", "../game.obb", "a/b.obb",
                "a\\b.obb", "bad\0.obb", "main.apk", ".obb", "\ud800.obb", "a".repeat(252) + ".obb",
                "é".repeat(126) + ".obb")) {
            expect(RequestException.class, () -> ObbFiles.destination(directory, name));
        }
        ObbFiles.destination(directory, "a".repeat(251) + ".obb");
        ObbFiles.destination(directory, "é".repeat(125) + "a.obb");
        for (String pkg : List.of(".", "..", "org.example/game", "org..example", "/org.game")) {
            expect(RequestException.class, () -> Arguments.packageName(pkg));
        }
        System.out.println("ok   OBB names and packages");

        check(ObbFiles.replacementCredit(524_288, 1, 1) == 512);
        check(ObbFiles.replacementCredit(524_288, 0, 1) == 0);
        check(ObbFiles.replacementCredit(524_288, 1024, 2) == 0);
        check(ObbFiles.replacementCredit(7, 8, 1) == 7);
        check(ObbFiles.replacementCredit(Long.MAX_VALUE, Long.MAX_VALUE, 1) == Long.MAX_VALUE);
        System.out.println("ok   OBB replacement credits only allocated bytes without other links");

        Files.writeString(target, "old");
        ObbFiles.receive(target, bytes(), 3, 0, ALLOW, () -> {
            try {
                check(Files.readString(target).equals("old"));
                check(directory.toFile().list().length == 2);
                check(list(directory).equals(List.of(new Entry(NAME, 3))));
            } catch (IOException e) {
                throw new AssertionError(e);
            }
        }, ALLOW);
        checkPublished(target);
        System.out.println("ok   OBB replacement publishes only after the full stream");

        expect(EOFException.class, () ->
                ObbFiles.receive(target, bytes(), 4, 0, ALLOW, ALLOW, ALLOW));
        checkPublished(target);
        InputStream broken = new InputStream() {
            @Override public int read() throws IOException {
                throw new IOException("disconnected");
            }
        };
        expect(IOException.class, () ->
                ObbFiles.receive(target, broken, 3, 0, ALLOW, ALLOW, ALLOW));
        checkPublished(target);
        Wire.AccessCheck denied = () -> { throw new RequestException("locked"); };
        expect(RequestException.class, () ->
                ObbFiles.receive(target, bytes(), 3, 0, ALLOW, denied, ALLOW));
        checkPublished(target);
        System.out.println("ok   short, failed and cancelled streams preserve the old OBB");

        // The sender can cancel after the last byte, while Android rechecks the package.
        Files.writeString(target, "old");
        boolean[] connected = {true};
        Wire.AccessCheck connection = () -> {
            if (!connected[0]) {
                throw new RequestException("disconnected");
            }
        };
        for (int size : new int[] {0, 3}) {
            expect(RequestException.class, () -> ObbFiles.receive(target, bytes(), size, 0,
                    ALLOW, () -> connected[0] = false, connection));
            check(Files.readString(target).equals("old"));
            check(directory.toFile().list().length == 1);
            connected[0] = true;
        }
        ObbFiles.receive(target, bytes(), 3, 0, ALLOW, ALLOW, connection);
        checkPublished(target);
        System.out.println("ok   cancellation during the package check preserves the old OBB");

        InputStream unread = bytes();
        expect(RequestException.class, () ->
                ObbFiles.receive(target, unread, Long.MAX_VALUE, 0, ALLOW, ALLOW, ALLOW));
        expect(RequestException.class, () ->
                ObbFiles.receive(target, unread, -1, 0, ALLOW, ALLOW, ALLOW));
        check(unread.available() == 3);
        checkPublished(target);
        System.out.println("ok   OBB space and size checks precede the first read");

        long usable = directory.toFile().getUsableSpace();
        expect(RequestException.class, () ->
                ObbFiles.receive(target, unread, 3, usable * 2, ALLOW, ALLOW, ALLOW));
        check(unread.available() == 3);
        check(ObbFiles.room(directory, usable * 2) == 0);
        check(ObbFiles.room(directory, 0) > 0);
        checkPublished(target);
        System.out.println("ok   OBB transfers leave Android its reserve");

        String abandoned = ".01234567-89ab-cdef-0123-456789abcdef.tmp";
        Files.writeString(directory.resolve(abandoned), "half");
        ObbFiles.receive(target, bytes(), 3, 0, ALLOW, ALLOW, ALLOW);
        checkPublished(target);
        Files.writeString(directory.resolve(abandoned), "half");
        check(list(directory).equals(List.of(new Entry(NAME, 3))));
        checkPublished(target);
        // The game can keep files of its own here.
        Path own = Files.writeString(directory.resolve(".cache.tmp"), "own");
        Path second = ObbFiles.destination(directory, "patch.obb");
        ObbFiles.receive(target, bytes(), 3, 0, ALLOW, () -> {
            try {
                ObbFiles.receive(second, bytes(), 3, 0, ALLOW, ALLOW, ALLOW);
                list(directory);
            } catch (IOException e) {
                throw new AssertionError(e);
            }
        }, ALLOW);
        check(Files.readString(second).equals("new") && Files.readString(own).equals("own"));
        Files.delete(second);
        Files.delete(own);
        checkPublished(target);
        System.out.println("ok   abandoned OBB transfers are removed and running ones are kept");

        Path folder = Files.createDirectory(directory.resolve("folder.obb"));
        Path link = Files.createSymbolicLink(directory.resolve("link.obb"), target);
        check(list(directory).equals(List.of(new Entry(NAME, 3))));
        expect(RequestException.class, () -> ObbFiles.remove(folder, ALLOW));
        expect(RequestException.class, () -> ObbFiles.remove(link, ALLOW));
        expect(IOException.class, () ->
                ObbFiles.receive(folder, bytes(), 3, 0, ALLOW, ALLOW, ALLOW));
        Files.delete(folder);
        Files.delete(link);
        checkPublished(target);
        Path elsewhere = Files.createDirectory(directory.resolveSibling("other"));
        Path moved = directory.resolveSibling("moved");
        expect(RequestException.class, () -> ObbFiles.receive(target, bytes(), 3, 0, ALLOW, () -> {
            try {
                Files.move(directory, moved);
                Files.createSymbolicLink(directory, elsewhere);
            } catch (IOException e) {
                throw new AssertionError(e);
            }
        }, ALLOW));
        check(list(elsewhere).isEmpty());
        checkPublished(moved.resolve(NAME));
        Files.writeString(elsewhere.resolve(NAME), "other");
        expect(IOException.class, () -> list(directory));
        expect(IOException.class, () -> ObbFiles.remove(target, ALLOW));
        expect(IOException.class, () ->
                ObbFiles.receive(target, bytes(), 3, 0, ALLOW, ALLOW, ALLOW));
        check(Files.readString(elsewhere.resolve(NAME)).equals("other"));
        Files.delete(directory);
        Files.move(moved, directory);
        expect(RequestException.class, () -> ObbFiles.receive(target, bytes(), 3, 0, ALLOW, () -> {
            try (var entries = Files.newDirectoryStream(directory, "*.tmp")) {
                Path temp = entries.iterator().next();
                Files.delete(temp);
                Files.createSymbolicLink(temp, elsewhere.resolve(NAME));
            } catch (IOException e) {
                throw new AssertionError(e);
            }
        }, () -> {
            throw new AssertionError("Checked the connection before the staged file");
        }));
        checkPublished(target);
        check(list(directory.resolveSibling("missing")).isEmpty());
        System.out.println("ok   OBB directory and temporary file replacements");

        // An app that Android hides from the service still has a directory in the root.
        Path root = Files.createDirectory(directory.resolveSibling("obb-root"));
        ObbFiles.refuseSharedDirectory(root, "org.example.Game");
        Files.createDirectory(root.resolve("org.example.game"));
        ObbFiles.refuseSharedDirectory(root, "org.example.game");
        ObbFiles.refuseSharedDirectory(root, "org.example.game2");
        expect(RequestException.class, () -> ObbFiles.refuseSharedDirectory(root, "org.example.Game"));
        expect(IOException.class, () ->
                ObbFiles.refuseSharedDirectory(root.resolve("missing"), "org.example.game"));
        System.out.println("ok   a directory spelled in another case belongs to another app");

        StorageRoot volume = StorageRoot.read(root.toFile());
        File[] original = {root.toFile(), elsewhere.toFile()};
        volume.requirePrimary(original);
        expect(RequestException.class, () -> volume.requirePrimary(new File[0]));
        Path game = root.resolve("org.example.game").resolve(NAME);
        Files.writeString(game, "new");
        Wire.AccessCheck switched = () ->
                volume.requirePrimary(new File[] {elsewhere.toFile(), root.toFile()});
        expect(RequestException.class, () -> ObbFiles.remove(game, switched));
        expect(RequestException.class, () -> ObbFiles.receive(game,
                new ByteArrayInputStream(new byte[] {4, 5, 6}), 3, 0, ALLOW, switched, ALLOW));
        checkPublished(game);
        Files.move(root, root.resolveSibling("old-root"));
        expect(RequestException.class, () -> volume.requirePrimary(original));
        Files.createDirectory(root);
        expect(RequestException.class, () -> volume.requirePrimary(original));
        StorageRoot.read(root.toFile()).requirePrimary(original);
        System.out.println("ok   a changed primary volume cancels OBB removal and publication");

        ObbFiles.Owner owner = new ObbFiles.Owner(10020, 100, 7, 120);
        owner.requireSame(new ObbFiles.Owner(10020, 100, 7, 120));
        owner.requireVersion(7);
        owner.requireUpdate(120);
        expectChange(() -> owner.requireVersion(8));
        expectChange(() -> owner.requireVersion((1L << 32) | 7));
        expectChange(() -> owner.requireUpdate(121));
        for (ObbFiles.Owner replacement : List.of(
                new ObbFiles.Owner(10021, 100, 7, 120), new ObbFiles.Owner(10020, 200, 7, 120),
                new ObbFiles.Owner(10020, 100, 8, 120), new ObbFiles.Owner(10020, 100, 7, 121),
                new ObbFiles.Owner(10020, 100, (1L << 32) | 7, 120))) {
            Wire.AccessCheck changed = () -> owner.requireSame(replacement);
            expectChange(() -> ObbFiles.remove(target, changed));
            expectChange(() -> ObbFiles.receive(target, new ByteArrayInputStream(new byte[] {4, 5, 6}),
                    3, 0, ALLOW, changed, ALLOW));
            checkPublished(target);
        }
        System.out.println("ok   an app change cancels OBB removal and publication");

        // An empty stream checks access once before opening and again before publication.
        // PackageManager can finish an update while the second lock query is in flight.
        ObbFiles.Owner[] installed = {owner};
        int[] accessChecks = {0};
        expectChange(() -> ObbFiles.receive(target, InputStream.nullInputStream(), 0, 0, () -> {
            if (++accessChecks[0] == 2) {
                installed[0] = new ObbFiles.Owner(10020, 100, 7, 121);
            }
        }, () -> owner.requireSame(installed[0]), ALLOW));
        checkPublished(target);
        System.out.println("ok   recheck the OBB owner after the final lock query");

        ObbFiles.remove(target, ALLOW);
        check(list(directory).isEmpty());
        ObbFiles.receive(target, bytes(), 0, 0, ALLOW, ALLOW, ALLOW);
        check(Files.size(target) == 0);
        System.out.println("ok   list and remove skip links and directories and rename failures clean up");
    }

    private record Entry(String name, long size) {}

    private static List<Entry> list(Path directory) throws IOException {
        List<Entry> entries = new ArrayList<>();
        ObbFiles.list(directory, (name, size) -> entries.add(new Entry(name, size)));
        return entries;
    }

    private static ByteArrayInputStream bytes() {
        return new ByteArrayInputStream(new byte[] {'n', 'e', 'w'});
    }

    private static void checkPublished(Path target) throws IOException {
        check(Files.readString(target).equals("new"));
        check(target.getParent().toFile().list().length == 1);
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    private interface Body {
        void run() throws Exception;
    }

    private static void expectChange(Body body) throws Exception {
        try {
            body.run();
            throw new AssertionError("Accepted game data for a different app");
        } catch (RequestException expected) {
            check("app_changed".equals(expected.getCode()));
        }
    }

    private static void expect(Class<? extends Exception> type, Body body) throws Exception {
        try {
            body.run();
        } catch (Exception e) {
            if (type.isInstance(e)) {
                return;
            }
            throw e;
        }
        throw new AssertionError("Expected " + type.getSimpleName());
    }
}
