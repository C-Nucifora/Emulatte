package org.local.emulatte.guest;

import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.provider.Settings;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.util.Log;
import android.util.MemoryIntArray;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.UUID;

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

    /** Guarded by LOCK after startup recovery. */
    private static A11yConsent sConsent;
    // The keyboard can discard an obsolete watch without asking Settings on the main thread.
    private static volatile String sGrant;

    private A11ySession() {}

    /** Turns the service off if the last run ended before it could. Must not throw. */
    static void recover(Context context) {
        try {
            SharedPreferences prefs = preferences(context);
            A11yConsent consent = prefs.contains("instance")
                    ? new A11yConsent(UUID.fromString(prefs.getString("instance", null)),
                            UUID.fromString(prefs.getString("revision", null)),
                            prefs.getBoolean("active", false), prefs.getBoolean("revoked", false))
                    : A11yConsent.fresh();
            close(context, consent, true);
        } catch (RuntimeException e) {
            sConsent = null;
            Log.e(TAG, "accessibility recovery failed: " + e.getClass().getSimpleName());
        }
    }

    private static SharedPreferences preferences(Context context) {
        return context.createDeviceProtectedStorageContext()
                .getSharedPreferences("accessibility", Context.MODE_PRIVATE);
    }

    /** A failed write blocks further sessions in this process. */
    private static void save(Context context, A11yConsent consent) {
        sConsent = null;
        if (!preferences(context).edit()
                .putString("instance", consent.instance().toString())
                .putString("revision", consent.revision().toString())
                .putBoolean("active", consent.active())
                .putBoolean("revoked", consent.revoked()).commit()) {
            throw new IllegalStateException();
        }
        sConsent = consent;
    }

    private static A11yConsent close(Context context, A11yConsent consent, boolean wasOff) {
        return consent.close(new A11yConsent.Device() {
            @Override
            public boolean remove() {
                return disable(context, wasOff);
            }

            @Override
            public void save(A11yConsent closed) {
                A11ySession.save(context, closed);
            }
        });
    }

    static void status(Context context, JSONObject reply)
            throws JSONException, RequestException {
        synchronized (LOCK) {
            if (sConsent == null) {
                throw unavailable();
            }
            boolean enabled;
            try {
                // getString returns null both for a missing entry and some provider failures.
                Bundle result = context.getContentResolver().call(Settings.Secure.CONTENT_URI,
                        Settings.CALL_METHOD_GET_SECURE, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                        null);
                if (result == null || !result.containsKey(Settings.Secure.VALUE)) {
                    throw unavailable();
                }
                enabled = A11yServiceList.contains(result.getString(Settings.Secure.VALUE),
                        context.getPackageName(), A11yBridge.class.getName());
                A11yConsent observed = sConsent.status(enabled, sGrant != null);
                if (observed != sConsent) {
                    sGrant = null;
                    save(context, observed);
                }
            } catch (RuntimeException failure) {
                throw unavailable();
            }
            reply.put("enabled", enabled)
                    .put("instance", sConsent.instance().toString())
                    .put("revision", sConsent.revision().toString())
                    .put("revoked", sConsent.revoked());
        }
    }

    static boolean isOpen() {
        return sState == State.ON;
    }

    /**
     * Runs {@code disableSelf} and returns true unless a session is open. It edits the same list
     * as Android's settings. The lock keeps it out of {@link #end} and the next session, which
     * would take it for the user's choice.
     */
    static boolean refuse(Runnable disableSelf) {
        synchronized (LOCK) {
            if (sState == State.ON) {
                return false;
            }
            disableSelf.run();
            return true;
        }
    }

    /** A quick rejection only. The watch still checks Settings before reading and sending. */
    static boolean holdsGrant(String grant) {
        return isOpen() && grant.equals(sGrant);
    }

    static boolean allows(Context context, String grant) {
        synchronized (LOCK) {
            // An old watch or action must never check Settings on behalf of a new session.
            return grant.equals(sGrant) && check(context);
        }
    }

    private static boolean publishGrant(Context context, String grant) {
        synchronized (LOCK) {
            if (!check(context)) {
                return false;
            }
            sGrant = grant;
            return true;
        }
    }

    /** Hold LOCK across the read and save so neither cleanup nor a reconnect can pass them. */
    private static boolean check(Context context) {
        return sConsent != null && sConsent.checkListed(listed(context), revoked -> {
            sGrant = null;
            save(context, revoked);
        });
    }

    static void open(Context context, String revision, String grant, FileInputStream in,
            OutputStream out) throws RequestException {
        try {
            run(context, revision, grant, in, out);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | ErrnoException ignored) {
            // The Mac is gone. Never append an error reply to a stream.
        } catch (RuntimeException e) {
            throw unavailable();
        }
    }

    private static void run(Context context, String revision, String grant, FileInputStream in,
            OutputStream out) throws RequestException, InterruptedException, IOException,
            ErrnoException {
        begin(context, revision, in);
        boolean wasOff = false;
        boolean ready = false;
        boolean removed;
        try {
            wasOff = Settings.Secure.getInt(context.getContentResolver(),
                    Settings.Secure.ACCESSIBILITY_ENABLED, 0) == 0;
            enable(context, wasOff);
            if (A11yBridge.await(true, CONNECT_TIMEOUT_MS) && publishGrant(context, grant)) {
                Wire.writeReply(out, A11yJson.event("ready"));
                ready = true;
                while (A11yBridge.current() != null && allows(context, grant)) {
                    if (closed(in, POLL_MS)) {
                        return;
                    }
                }
            }
        } finally {
            removed = end(context, wasOff);
        }
        if (!ready) {
            if (removed) {
                throw new RequestException("Accessibility sharing turned off.", "revoked");
            }
            throw unavailable();
        }
        // A transient unbind leaves our component in Settings.
        Wire.writeReply(out, removed ? A11yJson.event("revoked") : A11yJson.event("disconnected"));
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

    private static void begin(Context context, String revision, FileInputStream in)
            throws RequestException, InterruptedException, IOException, ErrnoException {
        synchronized (LOCK) {
            // The Mac can reconnect while Android is still unbinding the service. If the setting
            // went off and on too fast for Android to notice, the service would never reconnect.
            while (sState == State.CLOSING) {
                LOCK.wait();
            }
            if (sState == State.ON) {
                throw new RequestException("An accessibility session is already open.", "busy");
            }
            if (sConsent == null || closed(in, 0)) {
                throw unavailable();
            }
            save(context, sConsent.begin(revision));
            A11yIds.beginSession();
            sState = State.ON;
        }
    }

    private static boolean end(Context context, boolean wasOff) throws InterruptedException {
        boolean gone = false;
        boolean removed = false;
        try {
            synchronized (LOCK) {
                sGrant = null;
                sState = State.CLOSING;
                if (sConsent == null || sConsent.revoked()) {
                    // A live check already tried to save the revocation. Remove any stale entry
                    // without replacing that decision or clearing a storage failure.
                    removed = sConsent != null;
                    disable(context, wasOff);
                } else {
                    // A failed enable can still have added our entry before someone turned it off.
                    removed = close(context, sConsent, wasOff).revoked();
                }
            }
            gone = A11yBridge.await(false, DISCONNECT_TIMEOUT_MS);
        } catch (RuntimeException e) {
            synchronized (LOCK) {
                sConsent = null;
            }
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
        return removed;
    }

    private static boolean listed(Context context) {
        return A11yServiceList.contains(services(context), context.getPackageName(),
                A11yBridge.class.getName());
    }

    private static void enable(Context context, boolean wasOff) {
        ContentResolver resolver = context.getContentResolver();
        if (!Settings.Secure.putString(resolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                A11yServiceList.add(services(context), context.getPackageName(),
                        A11yBridge.class.getName()))) {
            throw new IllegalStateException();
        }
        if (wasOff && !Settings.Secure.putInt(resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 1)) {
            throw new IllegalStateException();
        }
    }

    private static boolean disable(Context context, boolean wasOff) {
        ContentResolver resolver = context.getContentResolver();
        String name = Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES;
        return A11yServiceList.disable(context.getPackageName(),
                A11yBridge.class.getName(), () -> generation(resolver, name),
                () -> services(context), others -> {
                    // Unlike putString, update reports whether this write changed the setting.
                    ContentValues values = new ContentValues();
                    values.put(Settings.Secure.NAME, name);
                    values.put(Settings.Secure.VALUE, others);
                    return resolver.update(Settings.Secure.getUriFor(name), values, null, null) == 1;
                }, () -> {
                    if (wasOff) {
                        Settings.Secure.putInt(resolver, Settings.Secure.ACCESSIBILITY_ENABLED, 0);
                    }
                });
    }

    /** Read the per-setting counter that Android uses to invalidate its Settings cache. */
    private static Integer generation(ContentResolver resolver, String name) {
        Bundle args = new Bundle();
        args.putString(Settings.CALL_METHOD_TRACK_GENERATION_KEY, null);
        Bundle result = resolver.call(Settings.Secure.CONTENT_URI,
                Settings.CALL_METHOD_GET_SECURE, name, args);
        if (result == null) {
            return null;
        }
        try (MemoryIntArray array = result.getParcelable(
                Settings.CALL_METHOD_TRACK_GENERATION_KEY, MemoryIntArray.class)) {
            if (array != null && result.containsKey(Settings.CALL_METHOD_GENERATION_KEY)) {
                return result.getInt(Settings.CALL_METHOD_GENERATION_KEY);
            }
        } catch (IOException ignored) {
            // Without a reliable counter we cannot attribute the change to this session.
        }
        return null;
    }

    private static String services(Context context) {
        return Settings.Secure.getString(context.getContentResolver(),
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES);
    }

    private static RequestException unavailable() {
        return new RequestException("Android did not start the accessibility bridge.", "unavailable");
    }
}
