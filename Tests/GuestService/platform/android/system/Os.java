package android.system;

import java.io.FileDescriptor;

public class Os {
    public static long timeout;
    public static FileDescriptor shutdown;

    public static void setsockoptTimeval(FileDescriptor fd, int level, int option, StructTimeval value)
            throws ErrnoException {
        if (option != OsConstants.SO_RCVTIMEO) throw new AssertionError();
        timeout = value.millis();
    }

    public static void shutdown(FileDescriptor fd, int how) throws ErrnoException {
        if (how != OsConstants.SHUT_RDWR) throw new AssertionError();
        shutdown = fd;
    }

    public static FileDescriptor socket(int domain, int type, int protocol) { throw new AssertionError(); }
    public static void bind(FileDescriptor fd, VmSocketAddress address) { throw new AssertionError(); }
    public static void listen(FileDescriptor fd, int backlog) { throw new AssertionError(); }
    public static FileDescriptor accept(FileDescriptor fd, java.net.InetSocketAddress address) {
        throw new AssertionError();
    }
    public static void close(FileDescriptor fd) { throw new AssertionError(); }

    public static Runnable onWait;

    public static int poll(StructPollfd[] sockets, int wait) throws ErrnoException {
        if (wait == 0) {
            return 0;
        }
        onWait.run();
        return 1;
    }
}
