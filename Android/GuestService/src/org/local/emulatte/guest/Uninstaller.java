package org.local.emulatte.guest;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInstaller;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.util.Log;

import java.io.FileDescriptor;
import java.io.IOException;
import java.util.UUID;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/**
 * Removes an app after the user confirms it in Android. The service holds REQUEST_DELETE_PACKAGES
 * only, so PackageInstaller cannot remove anything for it without that confirmation.
 */
final class Uninstaller {
    private static final String TAG = "EmulatteGuestService";
    private static final String ACTION_STATUS = "org.local.emulatte.guest.UNINSTALL_STATUS.";
    /** The status and the news that the prompt closed travel separately. */
    private static final int SECONDS_AFTER_PROMPT = 5;

    private Uninstaller() {}

    /** Returns only once the package is gone. */
    static void uninstall(Context context, String name, FileDescriptor connection)
            throws RequestException, IOException {
        String packageName = ManageRules.packageName(name);
        AppPackages.requireUnlocked(context);
        ApplicationInfo app = AppPackages.require(context, packageName);
        ManageRules.refuseRemoval(
                packageName, context.getPackageName(), AppPackages.isSystem(app));
        AppPackages.refuseAdmin(context, packageName);

        BlockingQueue<Intent> statuses = new LinkedBlockingQueue<>();
        BroadcastReceiver receiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context ignored, Intent intent) {
                statuses.add(intent);
            }
        };
        String action = ACTION_STATUS + UUID.randomUUID();
        // Mutable because the installer adds the status extras to this intent.
        PendingIntent status = PendingIntent.getBroadcast(context, 0,
                new Intent(action).setPackage(context.getPackageName()),
                PendingIntent.FLAG_MUTABLE);
        try {
            context.registerReceiver(
                    receiver, new IntentFilter(action), Context.RECEIVER_NOT_EXPORTED);
            try (UninstallPromptActivity.Request prompt =
                    new UninstallPromptActivity.Request(context)) {
                AppPackages.requireUnlocked(context);
                requireConnected(connection);
                context.getPackageManager().getPackageInstaller()
                        .uninstall(packageName, status.getIntentSender());
                await(context, statuses, prompt, connection);
                Log.i(TAG, "uninstalled " + packageName);
            } finally {
                context.unregisterReceiver(receiver);
            }
        } finally {
            status.cancel();
        }
    }

    private static void await(Context context, BlockingQueue<Intent> statuses,
            UninstallPromptActivity.Request prompt, FileDescriptor connection)
            throws RequestException, IOException {
        int closedFor = 0;
        while (true) {
            Intent result;
            try {
                // A status wakes the wait immediately. There is no user decision deadline.
                result = statuses.poll(1, TimeUnit.SECONDS);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new RequestException("interrupted while waiting for the uninstaller");
            }
            if (result == null) {
                requireConnected(connection);
                prompt.check();
                AppPackages.requireUnlocked(context);
                if (prompt.closed() && ++closedFor > SECONDS_AFTER_PROMPT) {
                    throw new RequestException(
                            "Android closed the uninstall confirmation without a result");
                }
                continue;
            }
            int status = result.getIntExtra(
                    PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
            switch (status) {
                case PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                    Intent confirmation =
                            result.getParcelableExtra(Intent.EXTRA_INTENT, Intent.class);
                    if (confirmation == null) {
                        throw new RequestException(
                                "the uninstaller asked for confirmation without a prompt");
                    }
                    AppPackages.requireUnlocked(context);
                    requireConnected(connection);
                    prompt.show(confirmation);
                }
                case PackageInstaller.STATUS_SUCCESS -> {
                    return;
                }
                case PackageInstaller.STATUS_FAILURE_ABORTED -> throw new RequestException(
                        "the uninstall was cancelled in Android", "cancelled");
                default -> {
                    String detail =
                            result.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE);
                    throw new RequestException("uninstall " + describe(status)
                            + (detail == null ? "" : ": " + detail));
                }
            }
        }
    }

    private static String describe(int status) {
        return switch (status) {
            case PackageInstaller.STATUS_FAILURE_BLOCKED -> "blocked";
            case PackageInstaller.STATUS_FAILURE_CONFLICT -> "conflict";
            default -> "failed (status " + status + ")";
        };
    }

    private static void requireConnected(FileDescriptor connection) throws IOException {
        StructPollfd socket = new StructPollfd();
        socket.fd = connection;
        socket.events = (short) OsConstants.POLLIN;
        StructPollfd[] sockets = {socket};
        while (true) {
            try {
                // Nothing follows the request, so readability means EOF or an invalid payload.
                if (Os.poll(sockets, 0) != 0) {
                    throw new IOException("uninstall connection closed");
                }
                return;
            } catch (ErrnoException e) {
                if (e.errno != OsConstants.EINTR) {
                    throw new IOException("could not check uninstall connection", e);
                }
            }
        }
    }
}
