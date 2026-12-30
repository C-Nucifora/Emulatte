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
import java.util.Objects;
import java.util.UUID;

/** Keeps the selected files readable while the Mac save panels are open. Main thread only. */
public final class ExportGrantService extends Service {
    private static final String EXTRA_SELECTION = "org.local.emulatte.guest.EXPORT_SELECTION";
    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final Map<ExportPickerActivity.Request, Uri> ACTIVE = new LinkedHashMap<>();
    private static String sSelection;
    private int mStartId;

    static boolean hold(Context context, ExportPickerActivity.Request request, Uri uri) {
        if (ACTIVE.putIfAbsent(request, uri) != null || start(context)) {
            return true;
        }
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
            String previousSelection = sSelection;
            MAIN.post(() -> {
                if (Objects.equals(sSelection, previousSelection)
                        && !ACTIVE.isEmpty() && !start(context)) {
                    // Never hold a closed file's permission indefinitely.
                    ACTIVE.keySet().forEach(ExportPickerActivity.Request::reject);
                    ACTIVE.clear();
                    stop(context);
                }
            });
        }
    }

    /** A persistent system app can restart without Android redelivering its old starts. */
    static void stop(Context context) {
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
        // stopSelf(id) releases *all* starts through id. Give the new start every live
        // URI before releasing the old one, even when exports finish out of order.
        var files = new LinkedHashSet<>(ACTIVE.values()).iterator();
        ClipData clip = ClipData.newRawUri(null, files.next());
        while (files.hasNext()) {
            clip.addItem(new ClipData.Item(files.next()));
        }
        String selection = UUID.randomUUID().toString();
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
        sSelection = selection;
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
        if (sSelection.equals(intent.getStringExtra(EXTRA_SELECTION))) {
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
