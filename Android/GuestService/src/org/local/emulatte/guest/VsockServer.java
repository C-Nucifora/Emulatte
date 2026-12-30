package org.local.emulatte.guest;

import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.system.StructTimeval;
import android.system.VmSocketAddress;
import android.util.Log;

import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.IntUnaryOperator;

/** Accepts vsock connections from the host and answers one request on each. */
final class VsockServer implements Runnable {
    private static final String TAG = "EmulatteGuestService";
    /** Accepting only starts a thread, so this has to hold no more than a burst. */
    private static final int BACKLOG = 128;
    private static final long DRAIN_IDLE_MS = 5_000;

    // Both listeners share the clipboard. Number connections before their workers can race.
    private static final AtomicLong sNextConnection = new AtomicLong();

    private final RequestHandler mHandler;
    private final int mPort;
    private final IntUnaryOperator mPeerCid;
    private final ThreadFactory mConnections;

    VsockServer(RequestHandler handler, int port) {
        this(handler, port, VsockServer::peerCid, task -> new Thread(task, "vsock-connection"));
    }

    /** {@code peerCid} maps a connected socket to the CID at its other end. */
    VsockServer(RequestHandler handler, int port, IntUnaryOperator peerCid, ThreadFactory connections) {
        mPort = port;
        mHandler = handler;
        mPeerCid = peerCid;
        mConnections = connections;
    }

    private static native int peerCid(int fd);

    // Nothing may escape this thread or a connection thread. An uncaught exception kills the
    // process, and RescueParty can answer a crash-looping persistent app with a factory reset
    // prompt.
    @Override
    public void run() {
        new ListenerRetry().run(this::listen,
                t -> Log.e(TAG, "vsock listener failed, retrying", t), SystemClock::sleep);
    }

    private void listen(Runnable accepted) throws ErrnoException, IOException {
        System.loadLibrary("playerguest_jni");
        FileDescriptor listener = Os.socket(
                OsConstants.AF_VSOCK, OsConstants.SOCK_STREAM | OsConstants.SOCK_CLOEXEC, 0);
        try {
            Os.bind(listener, new VmSocketAddress(mPort, OsConstants.VMADDR_CID_ANY));
            Os.listen(listener, BACKLOG);
            Log.i(TAG, "listening on vsock port " + mPort);
            while (true) {
                accept(listener, accepted);
            }
        } finally {
            Os.close(listener);
        }
    }

    /** Calls {@code accepted} once a connection from the host has its own thread. */
    void accept(FileDescriptor listener, Runnable accepted) throws ErrnoException, IOException {
        FileDescriptor connection = Os.accept(listener, (InetSocketAddress) null);
        ParcelFileDescriptor pending = null;
        try {
            long started;
            long order;
            try {
                started = SystemClock.elapsedRealtime();
                order = sNextConnection.incrementAndGet();
                pending = ParcelFileDescriptor.dup(connection);
            } finally {
                Os.close(connection);
            }

            int cid = mPeerCid.applyAsInt(pending.getFd());
            if (cid != OsConstants.VMADDR_CID_HOST) {
                Log.w(TAG, "rejected connection from CID " + Integer.toUnsignedString(cid));
                return;
            }
            ParcelFileDescriptor socket = pending;
            mConnections.newThread(() -> serve(socket, started, order)).start();
            pending = null; // Only serve owns the duplicate now.
        } finally {
            if (pending != null) {
                pending.close();
            }
        }
        // Only now does the listener work. One that fails after each accept must still back off.
        accepted.run();
    }

    private void serve(ParcelFileDescriptor socket, long started, long order) {
        try (socket) {
            FileInputStream in = new FileInputStream(socket.getFileDescriptor());
            OutputStream out = new FileOutputStream(socket.getFileDescriptor());
            JSONObject reply = new JSONObject().put("v", RequestHandler.VERSION);
            WindowRequest first = mPort == GuestAccess.WINDOW_PORT
                    ? new WindowRequest(in, SystemClock::elapsedRealtime,
                            millis -> timeout(socket, millis), started) : null;
            boolean responding = false;
            try {
                GuestAccess access = GuestAccess.read(mPort, first == null ? in : first);
                try (Displays displays = mHandler.displays(access)) {
                    mHandler.monitor(displays, () -> disconnect(socket));
                    String frame = Wire.readRequest(first == null ? in : first);
                    if (first != null) {
                        first.finish();
                    }
                    if (mHandler.handle(access, displays, frame, in, out, reply, order)) {
                        return;
                    }
                    if (displays.active()) {
                        responding = true;
                        Wire.writeReply(out, reply.put("ok", true).toString());
                    }
                    return;
                }
            } catch (java.net.SocketTimeoutException e) {
                // No complete first request. Do not wait again to drain it.
                return;
            } catch (RequestException e) {
                reply.put("error", e.getMessage());
                if (e.getCode() != null) {
                    reply.put("code", e.getCode());
                }
            } catch (Throwable t) {
                if (responding) {
                    return;
                }
                // Exceptions can contain paths, clipboard text or notification content.
                Log.e(TAG, "request failed: " + t.getClass().getSimpleName());
                reply.put("error", "Android could not complete the request.");
            }
            Wire.writeReply(out, reply.put("ok", false).toString());
            try {
                drain(socket, first == null ? in : first);
            } catch (java.net.SocketTimeoutException ignored) {
                // A window gets only the unspent part of the first request deadline.
            }
        } catch (Throwable t) {
            Log.w(TAG, "connection failed: " + t.getClass().getSimpleName());
        }
    }

    private static void timeout(ParcelFileDescriptor socket, long millis) throws IOException {
        try {
            Os.setsockoptTimeval(socket.getFileDescriptor(), OsConstants.SOL_SOCKET,
                    OsConstants.SO_RCVTIMEO, StructTimeval.fromMillis(millis));
        } catch (ErrnoException e) {
            throw e.rethrowAsIOException();
        }
    }

    /** Only for requests with no more input. A half-close also ends the request. */
    static boolean pollDisconnected(StructPollfd[] socket) throws ErrnoException {
        while (true) {
            try {
                return Os.poll(socket, 0) != 0;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) {
                    throw e;
                }
            }
        }
    }

    private static void disconnect(ParcelFileDescriptor socket) {
        try {
            Os.shutdown(socket.getFileDescriptor(), OsConstants.SHUT_RDWR);
        } catch (ErrnoException | RuntimeException ignored) {
            // The peer may have closed at the same time.
        }
    }

    /**
     * Discards what the host is still sending. Closing a socket with unread data resets it, which
     * could cost the host an error reply it has not read yet. Stops when the host closes or goes
     * quiet.
     */
    private static void drain(ParcelFileDescriptor socket, InputStream in)
            throws IOException {
        timeout(socket, DRAIN_IDLE_MS);
        byte[] discarded = new byte[1 << 16];
        // FileInputStream returns 0, not an exception, when the receive timeout expires.
        while (in.read(discarded) > 0) {
            continue;
        }
    }
}
