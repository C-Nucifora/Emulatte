package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.app.PendingIntent;
import android.content.ActivityNotFoundException;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.IntentSender;
import android.content.pm.PackageInstaller;
import android.content.pm.PackageManager;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.util.AndroidRuntimeException;
import android.util.Log;
import android.view.Display;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.regex.Pattern;

/** Streams APKs from the host into a PackageInstaller session that the user confirms. */
final class Installer {
    private static final String TAG = "EmulatteGuestService";
    private static final String ACTION_STATUS = "org.local.emulatte.guest.INSTALL_STATUS.";

    // Requiring .apk also keeps out names the installer treats specially, such as *.removed.
    private static final Pattern PART_NAME = Pattern.compile("[A-Za-z0-9_][A-Za-z0-9._-]*\\.apk");

    private record Part(String name, long size) {}

    private final Context mContext;
    private final PackageInstaller mPackageInstaller;

    Installer(Context context) {
        mContext = context;
        mPackageInstaller = context.getPackageManager().getPackageInstaller();
        // No connection survives a restart, so nobody is waiting for these.
        try {
            for (PackageInstaller.SessionInfo session : mPackageInstaller.getMySessions()) {
                abandon(session.getSessionId());
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "could not clean up previous install sessions", e);
        }
    }

    /** Returns only once the package is installed. */
    void install(JSONObject request, FileInputStream body, OutputStream out)
            throws RequestException, IOException {
        AppPackages.requireUnlocked(mContext);
        String packageName = RequestHandler.requireString(request, "package");
        Arguments.packageName(packageName);
        List<Part> parts = parseParts(request);
        Obb.refuseSharedStorage(mContext, packageName);

        int sessionId = mPackageInstaller.createSession(sessionParams(packageName, parts));
        boolean installed = false;
        try {
            BlockingQueue<Intent> statuses = new LinkedBlockingQueue<>();
            BroadcastReceiver receiver = new BroadcastReceiver() {
                @Override
                public void onReceive(Context context, Intent intent) {
                    statuses.add(intent);
                }
            };
            String action = ACTION_STATUS + sessionId;
            // Mutable because the installer adds the status extras to this intent.
            PendingIntent status = PendingIntent.getBroadcast(mContext, sessionId,
                    new Intent(action).setPackage(mContext.getPackageName()),
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_MUTABLE);
            try {
                mContext.registerReceiver(
                        receiver, new IntentFilter(action), Context.RECEIVER_NOT_EXPORTED);
                try {
                    writeAndCommit(sessionId, parts, body, status.getIntentSender());
                    awaitInstalled(statuses, packageName, body.getFD(),
                            Boolean.TRUE.equals(request.opt("installPrompt")) ? out : null);
                    installed = true;
                } finally {
                    mContext.unregisterReceiver(receiver);
                }
            } finally {
                status.cancel();
            }
        } finally {
            if (!installed) {
                abandon(sessionId);
            }
        }
    }

    private static List<Part> parseParts(JSONObject request) throws RequestException {
        if (!(request.opt("parts") instanceof JSONArray array) || array.length() == 0) {
            throw new RequestException("parts must be a non-empty array");
        }
        List<Part> parts = new ArrayList<>();
        Set<String> names = new HashSet<>();
        for (int i = 0; i < array.length(); i++) {
            if (!(array.opt(i) instanceof JSONObject object)) {
                throw new RequestException("each part must be an object");
            }
            String name = RequestHandler.requireString(object, "name");
            long size = RequestHandler.requireInteger(object, "size");
            if (!PART_NAME.matcher(name).matches()) {
                throw new RequestException("part name is not a plain .apk file name: " + name);
            }
            if (!names.add(name)) {
                throw new RequestException("duplicate part name: " + name);
            }
            if (size <= 0) {
                throw new RequestException("part size must be positive: " + name);
            }
            parts.add(new Part(name, size));
        }
        return parts;
    }

    private static PackageInstaller.SessionParams sessionParams(
            String packageName, List<Part> parts) throws RequestException {
        long total = 0;
        try {
            for (Part part : parts) {
                total = Math.addExact(total, part.size());
            }
        } catch (ArithmeticException e) {
            throw new RequestException("part sizes are too large");
        }
        PackageInstaller.SessionParams params = new PackageInstaller.SessionParams(
                PackageInstaller.SessionParams.MODE_FULL_INSTALL);
        params.setAppPackageName(packageName);
        params.setSize(total);
        params.setInstallReason(PackageManager.INSTALL_REASON_USER);
        params.setPackageSource(PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE);
        // At commit, Android can ask the user to allow this source for this session only.
        params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED);
        return params;
    }

    private void writeAndCommit(int sessionId, List<Part> parts, FileInputStream body,
            IntentSender status) throws IOException, RequestException {
        try (PackageInstaller.Session session = mPackageInstaller.openSession(sessionId)) {
            for (Part part : parts) {
                try (OutputStream out = session.openWrite(part.name(), 0, part.size())) {
                    Wire.copyExactly(body, out, part.size(), () -> {});
                    session.fsync(out);
                }
            }
            requireConnected(body.getFD());
            AppPackages.requireUnlocked(mContext);
            session.commit(status);
        }
    }

    private static void requireConnected(FileDescriptor connection) throws IOException {
        StructPollfd socket = new StructPollfd();
        socket.fd = connection;
        socket.events = (short) OsConstants.POLLIN;
        StructPollfd[] sockets = {socket};
        while (true) {
            try {
                // After the last APK, readability means EOF or an invalid trailing payload.
                if (Os.poll(sockets, 0) != 0) {
                    throw new IOException("install connection closed");
                }
                return;
            } catch (ErrnoException e) {
                // Retry the socket check without discarding a pending installer prompt.
                if (e.errno != OsConstants.EINTR) {
                    throw new IOException("could not check install connection", e);
                }
            }
        }
    }

    private void awaitInstalled(BlockingQueue<Intent> statuses, String packageName,
            FileDescriptor connection, OutputStream promptEvents) throws RequestException, IOException {
        while (true) {
            Intent result;
            try {
                // A status wakes the wait immediately. There is no user decision deadline.
                result = statuses.poll(1, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new RequestException("interrupted while waiting for the installer");
            }
            if (result == null) {
                // A lock can follow confirmation while Android is still installing.
                requireConnected(connection);
                continue;
            }
            int status = result.getIntExtra(
                    PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
            if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
                AppPackages.requireUnlocked(mContext);
                showPrompt(result.getParcelableExtra(Intent.EXTRA_INTENT, Intent.class), connection);
                if (promptEvents != null) {
                    Wire.writeReply(promptEvents, "{\"v\":1,\"ok\":true,\"event\":\"installPrompt\"}");
                    promptEvents = null;
                }
            } else if (status == PackageInstaller.STATUS_SUCCESS) {
                Log.i(TAG, "installed " + packageName);
                return;
            } else {
                String detail = result.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE);
                throw new RequestException("install " + describe(status)
                        + (detail == null ? "" : ": " + detail),
                        status == PackageInstaller.STATUS_FAILURE_ABORTED ? "aborted" : null);
            }
        }
    }

    /**
     * Always uses a new task. Prompts for different sessions differ only in their extras, which
     * Android ignores when matching tasks. With NEW_TASK alone it would bring a cancelled
     * session's prompt back to the front and never show this one. Existing tasks stay untouched.
     */
    private void showPrompt(Intent prompt, FileDescriptor connection)
            throws RequestException, IOException {
        if (prompt == null) {
            throw new RequestException("the installer asked for confirmation without a prompt");
        }
        ActivityOptions options =
                ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY);
        prompt.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK);
        requireConnected(connection);
        try {
            mContext.startActivity(prompt, options.toBundle());
        } catch (ActivityNotFoundException | SecurityException | AndroidRuntimeException e) {
            String failure = "could not open Android's install confirmation";
            Log.w(TAG, failure, e);
            throw new RequestException(failure);
        }
    }

    private static String describe(int status) {
        return switch (status) {
            case PackageInstaller.STATUS_FAILURE_ABORTED -> "aborted";
            case PackageInstaller.STATUS_FAILURE_BLOCKED -> "blocked";
            case PackageInstaller.STATUS_FAILURE_CONFLICT -> "conflict";
            case PackageInstaller.STATUS_FAILURE_INCOMPATIBLE -> "incompatible";
            case PackageInstaller.STATUS_FAILURE_INVALID -> "invalid";
            case PackageInstaller.STATUS_FAILURE_STORAGE -> "out of storage";
            case PackageInstaller.STATUS_FAILURE_TIMEOUT -> "timed out";
            default -> "failed (status " + status + ")";
        };
    }

    private void abandon(int sessionId) {
        try {
            mPackageInstaller.abandonSession(sessionId);
        } catch (RuntimeException e) {
            // The system has already discarded a session whose install failed.
            Log.d(TAG, "session " + sessionId + " was already gone");
        }
    }
}
