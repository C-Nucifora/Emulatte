package android.os;

import java.io.FileDescriptor;

public record ParcelFileDescriptor(FileDescriptor getFileDescriptor) implements AutoCloseable {
    public static ParcelFileDescriptor dup(FileDescriptor descriptor) {
        throw new AssertionError("unexpected accept");
    }
    public int getFd() { throw new AssertionError("unexpected native call"); }
    public void close() {}
}
