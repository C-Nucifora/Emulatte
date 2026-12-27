package android.os;

import java.io.FileDescriptor;
import java.util.concurrent.atomic.AtomicInteger;

public record ParcelFileDescriptor(FileDescriptor getFileDescriptor) implements AutoCloseable {
    public static final int MODE_READ_ONLY = 0x10000000, MODE_WRITE_ONLY = 0x20000000,
            MODE_READ_WRITE = 0x30000000;
    public static int parseMode(String mode) {
        return mode.startsWith("rw") ? MODE_READ_WRITE
                : mode.startsWith("w") ? MODE_WRITE_ONLY : MODE_READ_ONLY;
    }
    public static boolean dupFails;
    public static final AtomicInteger closed = new AtomicInteger();
    public static ParcelFileDescriptor dup(FileDescriptor descriptor) throws java.io.IOException {
        if (dupFails) throw new java.io.IOException();
        return new ParcelFileDescriptor(descriptor);
    }
    public int getFd() { return 3; }
    public void close() { closed.incrementAndGet(); }
}
