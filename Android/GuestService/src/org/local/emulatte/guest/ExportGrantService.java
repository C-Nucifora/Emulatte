package org.local.emulatte.guest;

import android.app.Service;
import android.content.ClipData;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Map;
import java.util.UUID;

/** Keeps the selected files readable while the Mac save panels are open. Main thread only. */
public final class ExportGrantService extends Service {
    private static final String EXTRA_SELECTION = "org.local.emulatte.guest.EXPORT_SELECTION";
    private static final long DELIVERY_MILLIS = 5_000;
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final Map<ExportPickerActivity.Request, Uri> ACTIVE = new LinkedHashMap<>();
    private static Selection sSelection;
    private int mStartId;

    /** Android can install the grants and then miss the service callback. */
    private static final class Selection implements Runnable {
        final String id = UUID.randomUUID().toString();
        private final Context context;
        private boolean retried;
        private boolean delivered;

        Selection(Context context) {
            this.context = context;
        }

        @Override
        public void run() {
            if (sSelection != this) return;
            // A late callback from either attempt covers the same files.
            if (!retried && send(context, id)) {
                retried = true;
                MAIN.postDelayed(this, DELIVERY_MILLIS);
            } else {
                deliveryFailed(context);
            }
        }
    }

    static boolean hold(Context context, ExportPickerActivity.Request request, Uri uri) {
        // Equal URIs need one grant. If its start is pending, wait for that callback together.
        boolean duplicate = sSelection != null && ACTIVE.containsValue(uri);
        if (ACTIVE.putIfAbsent(request, uri) != null) return true;
        if (duplicate) {
            if (sSelection.delivered) request.granted(uri);
            return true;
        }
        if (start(context)) return true;
        // Android can have installed the grants before the delivery failed.
        release(context, request);
        return false;
    }

    static void release(Context context, ExportPickerActivity.Request request) {
        Uri previous = ACTIVE.remove(request);
        if (previous == null || ACTIVE.containsValue(previous)) {
            return;
        }
        if (ACTIVE.isEmpty()) {
            stop(context);
        } else if (!start(context)) {
            // Keep the previous grants during a retry, unless a new start supersedes it.
            Selection refused = sSelection;
            MAIN.post(() -> {
                if (sSelection == refused && !ACTIVE.isEmpty() && !start(context)) {
                    deliveryFailed(context);
                }
            });
        }
    }

    private static void deliveryFailed(Context context) {
        // Another export can already have a Mac save panel open. Restore its
        // grants without the failed selections. Only retry a smaller set.
        var removed = new LinkedHashSet<>(ACTIVE.values());
        ACTIVE.keySet().removeIf(ExportPickerActivity.Request::reject);
        // Rejecting a duplicate choice doesn't remove the confirmed export's URI.
        removed.removeAll(ACTIVE.values());
        if (!removed.isEmpty() && !ACTIVE.isEmpty() && start(context)) return;
        // Even the confirmed set couldn't be delivered. Drop stale grants.
        ACTIVE.clear();
        stop(context);
    }

    /** A persistent system app can restart without Android redelivering its old starts. */
    static void stop(Context context) {
        if (sSelection != null) MAIN.removeCallbacks(sSelection);
        sSelection = null;
        Intent service = new Intent(context, ExportGrantService.class);
        try {
            context.stopService(service);
        } catch (RuntimeException e) {
            // A failed Binder call must not crash the persistent guest application.
            MAIN.post(() -> {
                if (sSelection == null) {
                    try {
                        context.stopService(service);
                    } catch (RuntimeException ignored) {
                        // A late start also drops its own grants below.
                    }
                }
            });
        }
    }

    private static boolean start(Context context) {
        // The set of files changed. Even a refused start supersedes the old timeout
        // and callbacks, which could otherwise run before the posted retry.
        if (sSelection != null) MAIN.removeCallbacks(sSelection);
        Selection selection = new Selection(context);
        sSelection = selection;
        if (!send(context, selection.id)) return false;
        MAIN.postDelayed(selection, DELIVERY_MILLIS);
        return true;
    }

    private static boolean send(Context context, String selection) {
        // stopSelf(id) releases *all* starts through id. Give the new start every live
        // URI before releasing the old one, even when exports finish out of order.
        var files = new LinkedHashSet<>(ACTIVE.values()).iterator();
        ClipData clip = ClipData.newRawUri(null, files.next());
        while (files.hasNext()) {
            clip.addItem(new ClipData.Item(files.next()));
        }
        Intent hold = new Intent(context, ExportGrantService.class)
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .putExtra(EXTRA_SELECTION, selection);
        hold.setClipData(clip);
        try {
            if (context.startService(hold) == null) {
                return false;
            }
        } catch (RuntimeException e) {
            return false;
        }
        return true;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || sSelection == null) {
            // A disconnect or process restart left no connection for this selection.
            stopSelf(startId);
            return START_NOT_STICKY;
        }
        if (mStartId != 0) {
            stopSelf(mStartId);
        }
        // Android 17 allocates consecutive start IDs. A missed callback can leave
        // another grant between the last start we saw and this one.
        if (startId > 1 && startId - 1 != mStartId) {
            stopSelf(startId - 1);
        }
        mStartId = startId;
        // Android has installed this start's grants. A newer selection can already
        // be queued, so only acknowledge the requests in the current one.
        if (sSelection.id.equals(intent.getStringExtra(EXTRA_SELECTION))) {
            MAIN.removeCallbacks(sSelection);
            sSelection.delivered = true;
            ACTIVE.forEach(ExportPickerActivity.Request::granted);
        }
        // Keep the delivered start record so stopSelf can remove its URI permissions.
        return START_REDELIVER_INTENT;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
