package android.os;

import java.io.FileDescriptor;

public record ParcelFileDescriptor(FileDescriptor getFileDescriptor) implements AutoCloseable {
    public static final int MODE_READ_ONLY = 0x10000000, MODE_WRITE_ONLY = 0x20000000,
            MODE_READ_WRITE = 0x30000000;
    public static int parseMode(String mode) {
        return mode.startsWith("rw") ? MODE_READ_WRITE
                : mode.startsWith("w") ? MODE_WRITE_ONLY : MODE_READ_ONLY;
    }
    public static ParcelFileDescriptor dup(FileDescriptor descriptor) {
        throw new AssertionError("unexpected accept");
    }
    public int getFd() { throw new AssertionError("unexpected native call"); }
    public void close() {}
}
