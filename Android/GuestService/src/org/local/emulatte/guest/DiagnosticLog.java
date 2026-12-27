package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Binder;
import android.os.Bundle;
import android.os.Parcel;
import android.os.RemoteException;
import android.os.SystemClock;
import android.provider.Settings;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.view.Display;

import java.io.ByteArrayOutputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;

/** A single diagnostics connection owns the callback it gives to LogActivity. */
final class DiagnosticLog extends Binder {
    private static final String READER = "org.local.emulatte.logreader";
    /** The Mac accepts no more and keeps no more of any log in its bundle. */
    private static final int LIMIT = 512 * 1024;
    private static final int CHUNK = 32 * 1024;
    private static final String OK = "{\"v\":1,\"ok\":true}";
    private static final LogRequests REQUESTS = new LogRequests();
    private final long mDeadline = SystemClock.elapsedRealtime() + 60_000;
    private final Context mContext;
    private final FileInputStream mIn;
    private final int mUid;
    private ByteArrayOutputStream mLog = new ByteArrayOutputStream();
    private boolean mDone;

    private DiagnosticLog(Context context, FileInputStream in, int uid) {
        mContext = context;
        mIn = in;
        mUid = uid;
    }

    static void send(Context context, FileInputStream in) throws RequestException {
        requireUnlocked(context);
        SharedPreferences prefs = context.createDeviceProtectedStorageContext()
                .getSharedPreferences("diagnostics", Context.MODE_PRIVATE);
        int boot = Settings.Global.getInt(context.getContentResolver(), Settings.Global.BOOT_COUNT, -1);
        if (boot < 0) {
            throw unavailable();
        }
        REQUESTS.run(new LogRequests.Record() {
            @Override
            public long read() {
                return prefs.getInt("boot", -1) == boot ? prefs.getLong("next", 0) : 0;
            }

            @Override
            public boolean save(long uptime) {
                return prefs.edit().putInt("boot", boot).putLong("next", uptime).commit();
            }
        }, SystemClock::uptimeMillis, android.os.Process.getStartUptimeMillis(),
                readerFinished -> collect(context, in, readerFinished));
    }

    private static void collect(Context context, FileInputStream in, Runnable readerFinished)
            throws RequestException {
        requireUnlocked(context);
        PackageManager pm = context.getPackageManager();
        try {
            int uid = pm.getPackageUid(READER, 0);
            if (pm.checkSignatures(uid, android.os.Process.myUid()) != PackageManager.SIGNATURE_MATCH) {
                throw unavailable();
            }
            DiagnosticLog request = new DiagnosticLog(context, in, uid);
            Bundle extras = new Bundle();
            extras.putBinder("request", request);
            Intent intent = new Intent().setClassName(READER, READER + ".LogActivity")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK)
                    .putExtras(extras);
            context.startActivity(intent, ActivityOptions.makeBasic()
                    .setLaunchDisplayId(Display.DEFAULT_DISPLAY).toBundle());
            byte[] log = request.await(readerFinished);
            request.stream(log);
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            throw unavailable();
        }
    }

    private static RequestException unavailable() {
        return new RequestException("Android log unavailable.");
    }

    private static void requireUnlocked(Context context) throws RequestException {
        GuestApplication.sharingState(context).require("Unlock Android to collect logs.");
    }

    private int remaining() throws RequestException {
        requireUnlocked(mContext);
        DownloadImport.requireConnected(mIn);
        long millis = mDeadline - SystemClock.elapsedRealtime();
        if (millis <= 0) {
            throw unavailable();
        }
        return (int) millis;
    }

    @Override
    protected synchronized boolean onTransact(int code, Parcel data, Parcel reply, int flags)
            throws RemoteException {
        if (code != FIRST_CALL_TRANSACTION) {
            return super.onTransact(code, data, reply, flags);
        }
        if (getCallingUid() != mUid || mDone) {
            return false;
        }
        long identity = clearCallingIdentity();
        try {
            remaining();
            byte[] part = data.createByteArray();
            if (part != null) {
                if (part.length > CHUNK || part.length > LIMIT - mLog.size()) {
                    throw unavailable();
                }
                if (part.length == 0) {
                    if (data.readInt() != mLog.size()) {
                        throw unavailable();
                    }
                    mDone = true;
                    notifyAll();
                } else {
                    mLog.write(part, 0, part.length);
                }
            }
            reply.writeBoolean(true);
        } catch (RequestException e) {
            mLog = null;
            mDone = true;
            notifyAll();
            reply.writeBoolean(false);
        } finally {
            restoreCallingIdentity(identity);
        }
        return true;
    }

    private synchronized byte[] await(Runnable readerFinished) throws RequestException {
        try {
            while (!mDone) {
                wait(Math.min(remaining(), 500));
            }
            if (mLog == null) {
                throw unavailable();
            }
            // Only a valid final size confirms that the reader finished, even for an empty log.
            readerFinished.run();
            remaining();
            if (mLog.size() == 0) {
                throw unavailable();
            }
            return mLog.toByteArray();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw unavailable();
        } finally {
            mDone = true;
            mLog = null;
        }
    }

    // After the first frame the Mac expects lengths and raw bytes. Close on any
    // failure so it never mistakes an error frame for part of the log.
    private void stream(byte[] log) {
        try {
            StructPollfd socket = new StructPollfd();
            socket.fd = mIn.getFD();
            socket.events = (short) OsConstants.POLLOUT;
            int flags = Os.fcntlInt(socket.fd, OsConstants.F_GETFL, 0);
            Os.fcntlInt(socket.fd, OsConstants.F_SETFL, flags | OsConstants.O_NONBLOCK);
            byte[] ok = Wire.frame(OK);
            write(socket, ByteBuffer.wrap(ok));
            for (int offset = 0; offset < log.length; offset += CHUNK) {
                int size = Math.min(CHUNK, log.length - offset);
                write(socket, ByteBuffer.allocate(4 + size).putInt(size).put(log, offset, size).flip());
            }
            write(socket, ByteBuffer.allocate(4 + ok.length).putInt(0).put(ok).flip());
        } catch (RequestException | IOException | ErrnoException | RuntimeException ignored) {
            // VsockServer closes the socket.
        }
    }

    private void write(StructPollfd socket, ByteBuffer bytes)
            throws ErrnoException, IOException, RequestException {
        StructPollfd[] pending = {socket};
        while (bytes.hasRemaining()) {
            if (Os.poll(pending, remaining()) == 0 || socket.revents != OsConstants.POLLOUT) {
                throw unavailable();
            }
            remaining();
            Os.write(socket.fd, bytes);
        }
    }
}
