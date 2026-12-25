package org.local.emulatte.logreader;

import android.app.Activity;
import android.content.pm.PackageManager;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Parcel;
import android.os.Process;
import android.os.RemoteException;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.view.Gravity;
import android.widget.TextView;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/** Android only asks for log consent when the reader is the top app. */
public final class LogActivity extends Activity {
    private static final String GUEST = "org.local.emulatte.guest";
    private static final int CHUNK = 32 * 1024;
    private IBinder mRequest;
    private boolean mStarted;
    private volatile boolean mClosed;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        if (!GUEST.equals(getLaunchedFromPackage())
                || getPackageManager().checkSignatures(getLaunchedFromUid(), Process.myUid())
                        != PackageManager.SIGNATURE_MATCH) {
            finish();
            return;
        }
        Bundle extras = getIntent().getExtras();
        mRequest = extras == null ? null : extras.getBinder("request");
        if (state != null || mRequest == null) {
            finishAndRemoveTask();
            return;
        }
        TextView message = new TextView(this);
        message.setGravity(Gravity.CENTER);
        message.setText("Collecting the last five minutes of Android logs for Emulatte.");
        setContentView(message);
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused && !mStarted && mRequest != null && !isFinishing()) {
            mStarted = true;
            new Thread(this::collect, "diagnostics-log").start();
        }
    }

    @Override
    protected void onDestroy() {
        mClosed = true;
        super.onDestroy();
    }

    // DiagnosticLog gives this activity a one-use Binder. A null array checks access,
    // a nonempty array carries a chunk and an empty array confirms the final size.
    private void send(byte[] bytes, int offset, int count) throws RemoteException, IOException {
        Parcel data = Parcel.obtain();
        Parcel reply = Parcel.obtain();
        try {
            data.writeByteArray(bytes, offset, count);
            if (bytes != null && count == 0) {
                data.writeInt(bytes.length);
            }
            if (!mRequest.transact(IBinder.FIRST_CALL_TRANSACTION, data, reply, 0)
                    || !reply.readBoolean()) {
                throw new IOException("Collection ended");
            }
        } finally {
            data.recycle();
            reply.recycle();
        }
    }

    private void check() throws RemoteException, IOException {
        if (mClosed) {
            throw new IOException("Reader closed");
        }
        send(null, 0, 0);
    }

    private void collect() {
        byte[] complete = new byte[0];
        try {
            byte[] log = read();
            for (int offset = 0; offset < log.length; offset += CHUNK) {
                send(log, offset, Math.min(CHUNK, log.length - offset));
            }
            if (!mClosed) {
                complete = log;
            }
        } catch (Exception ignored) {
            // Never report log content or exception messages.
        } finally {
            try {
                send(complete, 0, 0);
            } catch (Exception ignored) {
                // The connection has gone away.
            }
            runOnUiThread(this::finishAndRemoveTask);
        }
    }

    private byte[] read() throws IOException, ErrnoException, RemoteException {
        check();
        long since = System.currentTimeMillis() - 5 * 60_000;
        // liblog's dumpAndClose request, without its five-second receive timeout.
        String request = "dumpAndClose lids=0,3,4 start=" + since / 1000 + ".000000000";
        LogSlice log = new LogSlice();
        try (LocalSocket socket = new LocalSocket(LocalSocket.SOCKET_SEQPACKET)) {
            socket.connect(new LocalSocketAddress("logdr", LocalSocketAddress.Namespace.RESERVED));
            socket.getOutputStream().write(request.getBytes(StandardCharsets.US_ASCII));
            InputStream in = socket.getInputStream();
            byte[] packet = new byte[LogSlice.PACKET_BYTES];
            StructPollfd watch = new StructPollfd();
            watch.fd = socket.getFileDescriptor();
            watch.events = (short) OsConstants.POLLIN;
            StructPollfd[] pending = {watch};
            long nextCheck = 0;
            while (true) {
                int ready = Os.poll(pending, 500);
                long now = SystemClock.elapsedRealtime();
                if (now >= nextCheck) {
                    check();
                    nextCheck = now + 500;
                }
                if (ready == 0) {
                    continue;
                }
                int count = in.read(packet);
                if (count <= 0) {
                    return log.bytes();
                }
                log.add(packet, count, Process.myUid(), since);
            }
        }
    }
}
