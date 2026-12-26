package android.os;

import java.io.FileDescriptor;

public record ParcelFileDescriptor(FileDescriptor getFileDescriptor) implements AutoCloseable {
    public static boolean dupFails;
    public static ParcelFileDescriptor dup(FileDescriptor descriptor) throws java.io.IOException {
        if (dupFails) throw new java.io.IOException();
        return new ParcelFileDescriptor(descriptor);
    }
    public int getFd() { return 3; }
    public void close() {}
}
