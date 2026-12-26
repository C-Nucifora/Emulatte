package org.local.emulatte.guest;

import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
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

/** Accepts vsock connections from the host and answers one request on each. */
final class VsockServer implements Runnable {
    private static final String TAG = "EmulatteGuestService";
    private static final int BACKLOG = 128;
    private static final long RETRY_DELAY_MS = 5_000;
    private static final long DRAIN_IDLE_MS = 5_000;

    private final RequestHandler mHandler;
    private final int mPort;

    VsockServer(RequestHandler handler, int port) {
        mPort = port;
        mHandler = handler;
    }

    private static native int peerCid(int fd);

    // Nothing may escape this thread or a connection thread. An uncaught exception kills the
    // process, and RescueParty can answer a crash-looping persistent app with a factory reset
    // prompt.
    @Override
    public void run() {
        while (true) {
            try {
                listen();
            } catch (Throwable t) {
                Log.e(TAG, "vsock listener failed, retrying", t);
            }
            SystemClock.sleep(RETRY_DELAY_MS);
        }
    }

    private void listen() throws ErrnoException, IOException {
        System.loadLibrary("playerguest_jni");
        FileDescriptor listener = Os.socket(
                OsConstants.AF_VSOCK, OsConstants.SOCK_STREAM | OsConstants.SOCK_CLOEXEC, 0);
        try {
            Os.bind(listener, new VmSocketAddress(mPort, OsConstants.VMADDR_CID_ANY));
            Os.listen(listener, BACKLOG);
            Log.i(TAG, "listening on vsock port " + mPort);
            while (true) {
                accept(listener);
            }
        } finally {
            Os.close(listener);
        }
    }

    private void accept(FileDescriptor listener) throws ErrnoException, IOException {
        FileDescriptor accepted = Os.accept(listener, (InetSocketAddress) null);
        ParcelFileDescriptor socket;
        try {
            socket = ParcelFileDescriptor.dup(accepted);
        } finally {
            Os.close(accepted);
        }

        int cid = peerCid(socket.getFd());
        if (cid != OsConstants.VMADDR_CID_HOST) {
            Log.w(TAG, "rejected connection from CID " + Integer.toUnsignedString(cid));
            socket.close();
            return;
        }
        new Thread(() -> serve(socket), "vsock-connection").start();
    }

    private void serve(ParcelFileDescriptor socket) {
        try (socket) {
            FileInputStream in = new FileInputStream(socket.getFileDescriptor());
            OutputStream out = new FileOutputStream(socket.getFileDescriptor());
            JSONObject reply = new JSONObject().put("v", RequestHandler.VERSION);
            boolean ok = false;
            try {
                GuestAccess access = GuestAccess.read(mPort, in);
                if (mHandler.handle(access, in, out, reply)) {
                    return;
                }
                ok = true;
            } catch (RequestException e) {
                reply.put("error", e.getMessage());
                if (e.getCode() != null) {
                    reply.put("code", e.getCode());
                }
            } catch (Throwable t) {
                // Exceptions can contain paths, clipboard text or notification content.
                Log.e(TAG, "request failed: " + t.getClass().getSimpleName());
                reply.put("error", "Android could not complete the request.");
            }
            Wire.writeReply(out, reply.put("ok", ok).toString());
            if (!ok) {
                drain(socket, in);
            }
        } catch (Throwable t) {
            Log.w(TAG, "connection failed: " + t.getClass().getSimpleName());
        }
    }

    /**
     * Discards what the host is still sending. Closing a socket with unread data resets it, which
     * could cost the host an error reply it has not read yet. Stops when the host closes or goes
     * quiet.
     */
    private static void drain(ParcelFileDescriptor socket, InputStream in)
            throws ErrnoException, IOException {
        Os.setsockoptTimeval(socket.getFileDescriptor(), OsConstants.SOL_SOCKET,
                OsConstants.SO_RCVTIMEO, StructTimeval.fromMillis(DRAIN_IDLE_MS));
        byte[] discarded = new byte[1 << 16];
        // FileInputStream returns 0, not an exception, when the receive timeout expires.
        while (in.read(discarded) > 0) {
            continue;
        }
    }
}
