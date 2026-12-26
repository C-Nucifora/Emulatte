package org.local.emulatte.guest;

import java.io.IOException;
import java.util.List;
import java.util.Set;
import java.util.TreeSet;
import java.util.function.BooleanSupplier;

/** The Mac's end of a share, without a socket. */
final class MacFolderSession {
    record Entry(String id, String name, boolean directory, long size, long modified,
            boolean writable) {}

    static MacFolderSession current;
    /** What the Mac holds open. */
    final Set<String> handles = new TreeSet<>();
    boolean refuses;
    private int next;

    static MacFolderSession current() { return current; }
    Entry root() { return new Entry("root", "Lab", true, 0, 0, true); }
    Entry stat(String id) { return root(); }
    List<Entry> list(String id) { return List.of(); }
    boolean child(String parent, String id) { return true; }
    Entry create(String parent, String name, boolean directory, int uid) { return root(); }

    synchronized String open(String id, String mode, boolean truncate) throws IOException {
        if (refuses) throw new IOException();
        String handle = "handle" + next++;
        handles.add(handle);
        return handle;
    }

    void truncate(String handle, BooleanSupplier cancelled) {}
    long size(String handle) { return 0; }
    int read(String handle, long offset, int size, byte[] data) { return size; }
    int write(String handle, long offset, int size, byte[] data) { return size; }
    void sync(String handle) {}

    synchronized void close(String handle) throws IOException {
        if (current != this || !handles.remove(handle)) throw new IOException();
    }
}
