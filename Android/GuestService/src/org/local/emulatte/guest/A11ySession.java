package org.local.emulatte.guest;

import android.content.ContentResolver;
import android.content.Context;
import android.os.SystemClock;
import android.provider.Settings;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.util.Log;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;

/**
 * Keeps {@link A11yBridge} on for the life of one connection. While any accessibility service is
 * on, every app builds accessibility trees and some apps refuse to run.
 */
final class A11ySession {
    private static final String TAG = "EmulatteGuestService";
    /** How long Android may take to connect the service, or to let go of it. */
    private static final long CONNECT_TIMEOUT_MS = 10_000;
    private static final long DISCONNECT_TIMEOUT_MS = 5_000;
    private static final int POLL_MS = 1_000;

    private enum State { OFF, ON, CLOSING }

    private static final Object LOCK = new Object();
    private static volatile State sState = State.OFF;

    private A11ySession() {}

    /** Turns the service off if the last run ended before it could. Must not throw. */
    static void recover(Context context) {
        try {
            if (A11yServiceList.contains(services(context), context.getPackageName(),
                    A11yBridge.class.getName())) {
                disable(context, true);
            }
        } catch (RuntimeException e) {
            Log.e(TAG, "accessibility recovery failed: " + e.getClass().getSimpleName());
        }
    }

    static boolean isOpen() {
        return sState == State.ON;
    }

    static void open(Context context, FileInputStream in, OutputStream out)
            throws RequestException {
        try {
            run(context, in, out);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private static void run(Context context, FileInputStream in, OutputStream out)
            throws RequestException, InterruptedException {
        begin();
        boolean wasOff = false;
        try {
            try {
                wasOff = enable(context);
            } catch (RuntimeException e) {
                throw unavailable();
            }
            if (!A11yBridge.await(true, CONNECT_TIMEOUT_MS)) {
                throw unavailable();
            }
            try {
                Wire.writeReply(out, A11yJson.event("ready"));
                while (A11yBridge.current() != null) {
                    if (closed(in, POLL_MS)) {
                        return;
                    }
                }
                // Someone turned the service off in Android's settings.
                Wire.writeReply(out, A11yJson.event("disconnected"));
            } catch (IOException | ErrnoException ignored) {
                // The Mac is gone. Never append an error reply to a stream.
            }
        } finally {
            end(context, wasOff);
        }
    }

    /** Returns true if the host has closed the connection or sent something it should not have. */
    static boolean closed(FileInputStream in, int waitMillis) throws IOException, ErrnoException {
        StructPollfd socket = new StructPollfd();
        socket.fd = in.getFD();
        socket.events = (short) OsConstants.POLLIN;
        try {
            return Os.poll(new StructPollfd[] {socket}, waitMillis) != 0;
        } catch (ErrnoException e) {
            if (e.errno == OsConstants.EINTR) {
                return false;
            }
            throw e;
        }
    }

    private static void begin() throws RequestException, InterruptedException {
        synchronized (LOCK) {
            // The Mac can reconnect while Android is still unbinding the service. If the setting
            // went off and on too fast for Android to notice, the service would never reconnect.
            while (sState == State.CLOSING) {
                LOCK.wait();
            }
            if (sState == State.ON) {
                throw new RequestException("An accessibility session is already open.", "busy");
            }
            sState = State.ON;
        }
    }

    private static void end(Context context, boolean wasOff) throws InterruptedException {
        synchronized (LOCK) {
            sState = State.CLOSING;
        }
        boolean gone = false;
        try {
            disable(context, wasOff);
            gone = A11yBridge.await(false, DISCONNECT_TIMEOUT_MS);
        } catch (RuntimeException e) {
            // The next start of this process tries again.
            Log.e(TAG, "accessibility setting not restored: " + e.getClass().getSimpleName());
        } finally {
            if (!gone) {
                // The write failed, or someone turned the service on by hand in the meantime.
                A11yBridge.shutDown();
            }
            synchronized (LOCK) {
                sState = State.OFF;
                LOCK.notifyAll();
            }
        }
    }

    /** Returns true if accessibility was off before. */
    private static boolean enable(Context context) {
        ContentResolver resolver = context.getContentResolver();
        boolean wasOff = Settings.Secure.getInt(
                resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0) == 0;
        Settings.Secure.putString(resolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                A11yServiceList.add(services(context), context.getPackageName(),
                        A11yBridge.class.getName()));
        if (wasOff) {
            Settings.Secure.putInt(resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1);
        }
        return wasOff;
    }

    private static void disable(Context context, boolean wasOff) {
        ContentResolver resolver = context.getContentResolver();
        // Read the list again. Another service can have been turned on or off in the meantime.
        String others = A11yServiceList.remove(services(context), context.getPackageName(),
                A11yBridge.class.getName());
        Settings.Secure.putString(
                resolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, others);
        if (wasOff && others == null) {
            Settings.Secure.putInt(resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0);
        }
    }

    private static String services(Context context) {
        return Settings.Secure.getString(context.getContentResolver(),
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES);
    }

    private static RequestException unavailable() {
        return new RequestException("Android did not start the accessibility bridge.", "unavailable");
    }
}
