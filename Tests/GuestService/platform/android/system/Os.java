package android.system;

import java.io.FileDescriptor;

public class Os {
    public static long timeout;
    public static long writeTimeout;
    public static Runnable onShutdown;
    public static FileDescriptor shutdown;

    public static void setsockoptTimeval(FileDescriptor fd, int level, int option, StructTimeval value)
            throws ErrnoException {
        if (option == OsConstants.SO_SNDTIMEO && level == OsConstants.SOL_SOCKET) {
            writeTimeout = value.millis();
            return;
        }
        if (option != OsConstants.SO_RCVTIMEO) throw new AssertionError();
        timeout = value.millis();
    }

    public static void shutdown(FileDescriptor fd, int how) throws ErrnoException {
        if (how != OsConstants.SHUT_RDWR) throw new AssertionError();
        shutdown = fd;
        if (onShutdown != null) onShutdown.run();
    }

    public static FileDescriptor socket(int domain, int type, int protocol) { throw new AssertionError(); }
    public static void bind(FileDescriptor fd, VmSocketAddress address) { throw new AssertionError(); }
    public static void listen(FileDescriptor fd, int backlog) { throw new AssertionError(); }
    public static FileDescriptor connection;
    public static int closed;
    public static boolean closeFails;
    public static FileDescriptor accept(FileDescriptor fd, java.net.InetSocketAddress address)
            throws ErrnoException {
        if (connection == null) throw new ErrnoException();
        return connection;
    }
    public static void close(FileDescriptor fd) throws ErrnoException {
        if (fd != connection) throw new AssertionError("wrong descriptor");
        closed++;
        if (closeFails) throw new ErrnoException();
    }

    public static Runnable onWait;
    public interface Probe {
        int poll(StructPollfd[] sockets) throws ErrnoException;
    }
    public static Probe probe = sockets -> 0;

    public static int poll(StructPollfd[] sockets, int wait) throws ErrnoException {
        if (wait == 0) {
            return probe.poll(sockets);
        }
        onWait.run();
        return 1;
    }
}
