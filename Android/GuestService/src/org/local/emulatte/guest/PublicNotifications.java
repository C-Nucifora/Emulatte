package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.os.Process;
import android.os.UserHandle;
import android.provider.Settings;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;
import android.view.Display;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.ArrayDeque;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.CopyOnWriteArraySet;

/** Mirrors new public notifications only while the host has an open watch. */
public final class PublicNotifications extends NotificationListenerService {
    private static volatile PublicNotifications sListener;
    private final Set<Watch> mWatches = new CopyOnWriteArraySet<>();

    static boolean access(Context context, boolean request) throws RequestException {
        try {
            ComponentName listener = new ComponentName(context, PublicNotifications.class);
            boolean granted = context.getSystemService(NotificationManager.class)
                    .isNotificationListenerAccessGranted(listener);
            if (request && !granted) {
                Intent settings = new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                        .setPackage("com.android.settings")
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                ActivityOptions options =
                        ActivityOptions.makeBasic().setLaunchDisplayId(Display.DEFAULT_DISPLAY);
                context.startActivity(settings, options.toBundle());
            }
            return granted;
        } catch (RuntimeException e) {
            throw new RequestException("Android notification access settings are unavailable.");
        }
    }

    static void watch(Context context, FileInputStream in, OutputStream out)
            throws IOException, RequestException, JSONException {
        if (!access(context, false)) {
            throw new RequestException("Allow notification access for Emulatte Guest Service first.");
        }
        PublicNotifications listener = sListener;
        if (listener == null) {
            // Settings can report a grant before Android has bound the service.
            Wire.writeReply(out, event("disconnected").toString());
            return;
        }
        StructPollfd socket = new StructPollfd();
        socket.fd = in.getFD();
        socket.events = (short) OsConstants.POLLIN;
        try {
            // A stalled reader must not keep a watch alive after access is revoked.
            int flags = Os.fcntlInt(socket.fd, OsConstants.F_GETFL, 0);
            Os.fcntlInt(socket.fd, OsConstants.F_SETFL, flags | OsConstants.O_NONBLOCK);
        } catch (ErrnoException e) {
            throw new RequestException("Could not prepare the notification connection.");
        }

        Watch watch = new Watch();
        IntentFilter transitions = new IntentFilter(Intent.ACTION_SCREEN_OFF);
        transitions.addAction(Intent.ACTION_USER_PRESENT);
        transitions.addAction(Intent.ACTION_USER_BACKGROUND);
        transitions.addAction(Intent.ACTION_USER_FOREGROUND);
        context.registerReceiver(watch, transitions, Context.RECEIVER_NOT_EXPORTED);
        try {
            listener.mWatches.add(watch);
            watch.stream(context, listener, new StructPollfd[] {socket}, out);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | ErrnoException ignored) {
            // A closed or full socket can have a partial frame. Never append an error reply.
        } finally {
            listener.mWatches.remove(watch);
            context.unregisterReceiver(watch);
        }
    }

    @Override
    public void onListenerConnected() {
        sListener = this;
    }

    @Override
    public void onListenerDisconnected() {
        if (sListener == this) {
            sListener = null;
        }
        for (Watch watch : mWatches) {
            watch.disconnect();
        }
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn, RankingMap rankings) {
        if (sListener != this || mWatches.isEmpty()) {
            return;
        }
        // Avoid reading extras for a locked or inactive user. An ineligible
        // update must still retract any previously mirrored version.
        Post post = null;
        for (Watch watch : mWatches) {
            if (watch.accepts(sbn.getPostTime())) {
                if (unlocked(this)) {
                    post = publicPost(sbn, rankings);
                }
                break;
            }
        }
        for (Watch watch : mWatches) {
            watch.update(sbn.getKey(), post);
        }
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankings) {
        for (Watch watch : mWatches) {
            watch.update(sbn.getKey(), null);
        }
    }

    @Override
    public void onNotificationRankingUpdate(RankingMap rankings) {
        for (Watch watch : mWatches) {
            watch.rankingChanged();
        }
    }

    private record Post(long time, String packageName, String title, String text) {}

    private static Post publicPost(StatusBarNotification sbn, RankingMap rankings) {
        try {
            UserHandle user = Process.myUserHandle();
            Notification n = sbn.getNotification();
            if (!user.equals(sbn.getUser())
                    || !user.equals(UserHandle.getUserHandleForUid(sbn.getUid()))
                    || n.visibility != Notification.VISIBILITY_PUBLIC
                    || (n.flags & Notification.FLAG_LOCAL_ONLY) != 0
                    || !visible(sbn.getKey(), rankings)) {
                return null;
            }
            // Never fall back to publicVersion, expanded text, messages, intents or other extras.
            String title = plainText(n.extras, Notification.EXTRA_TITLE);
            String text = plainText(n.extras, Notification.EXTRA_TEXT);
            if (!title.isBlank() || !text.isBlank()) {
                return new Post(sbn.getPostTime(), sbn.getPackageName(), title, text);
            }
        } catch (RuntimeException ignored) {
            // A malformed parcel can put its contents in the exception message.
        }
        return null;
    }

    @SuppressWarnings("deprecation")
    private static String plainText(Bundle extras, String key) {
        // Typed Bundle getters log a warning on a mismatched type. Inspect only these two keys.
        return extras.get(key) instanceof CharSequence value ? value.toString() : "";
    }

    private static boolean visible(String key, RankingMap rankings) {
        try {
            Ranking ranking = new Ranking();
            if (rankings == null || !rankings.getRanking(key, ranking)
                    || ranking.isSuspended() || ranking.hasSensitiveContent()
                    || ranking.getImportance() == NotificationManager.IMPORTANCE_NONE) {
                return false;
            }
            NotificationChannel channel = ranking.getChannel();
            return channel != null && channel.getImportance() != NotificationManager.IMPORTANCE_NONE
                    && allowsPublic(channel.getLockscreenVisibility())
                    && allowsPublic(ranking.getLockscreenVisibilityOverride());
        } catch (RuntimeException ignored) {
            return false;
        }
    }

    private static boolean allowsPublic(int visibility) {
        return visibility == Notification.VISIBILITY_PUBLIC
                || visibility == Ranking.VISIBILITY_NO_OVERRIDE;
    }

    private static boolean unlocked(Context context) {
        return GuestApplication.sharingAllowed(context);
    }

    private static String label(Context context, String packageName) {
        PackageManager pm = context.getPackageManager();
        try {
            return pm.getApplicationInfo(packageName, PackageManager.ApplicationInfoFlags.of(0))
                    .loadLabel(pm).toString();
        } catch (PackageManager.NameNotFoundException | RuntimeException ignored) {
            return packageName;
        }
    }

    private static JSONObject event(String name) throws JSONException {
        return new JSONObject().put("v", RequestHandler.VERSION).put("ok", true).put("event", name);
    }

    /** The connection thread handles package lookups, ranking refreshes and socket I/O. */
    private static final class Watch extends BroadcastReceiver {
        private long mSince = Long.MAX_VALUE;
        private final Map<String, Post> mPending = new LinkedHashMap<>();
        private final Map<String, String> mSent = new HashMap<>();
        private final ArrayDeque<String> mRemoved = new ArrayDeque<>();
        private boolean mRankingChanged;
        private volatile boolean mDisconnected;

        @Override
        public void onReceive(Context context, Intent intent) {
            // Discard work that straddled a lock or user switch, even between idle checks.
            String action = intent.getAction();
            reset(Intent.ACTION_USER_PRESENT.equals(action)
                    || Intent.ACTION_USER_FOREGROUND.equals(action));
        }

        private synchronized void reset(boolean accepting) {
            mSince = accepting ? System.currentTimeMillis() : Long.MAX_VALUE;
            mRankingChanged = false;
            mPending.clear();
            mRemoved.addAll(mSent.values());
            mSent.clear();
            notifyAll();
        }

        synchronized void disconnect() {
            mDisconnected = true;
            mPending.clear();
            mSent.clear();
            mRemoved.clear();
            notifyAll();
        }

        synchronized boolean accepts(long time) {
            return !mDisconnected && time >= mSince;
        }

        synchronized void update(String key, Post post) {
            if (mDisconnected) {
                return;
            }
            // Move a frequently updated key to the back so it cannot starve other posts.
            mPending.remove(key);
            if (post == null || !accepts(post.time())) {
                retract(key);
            } else {
                mPending.put(key, post);
            }
            notifyAll();
        }

        private synchronized void retract(String key) {
            String id = mSent.remove(key);
            if (id != null) {
                mRemoved.add(id);
            }
        }

        synchronized void rankingChanged() {
            if (!mSent.isEmpty() || !mPending.isEmpty()) {
                mRankingChanged = true;
                notifyAll();
            }
        }

        private void refresh(PublicNotifications listener) {
            String[] keys;
            synchronized (this) {
                if (mSince == Long.MAX_VALUE) {
                    mSince = System.currentTimeMillis();
                }
                if (!mRankingChanged) {
                    return;
                }
                mRankingChanged = false;
                keys = mSent.keySet().toArray(new String[0]);
            }
            RankingMap rankings = listener.getCurrentRanking();
            for (String key : keys) {
                if (!visible(key, rankings)) {
                    retract(key);
                }
            }
        }

        void stream(Context context, PublicNotifications listener,
                StructPollfd[] socket, OutputStream out)
                throws IOException, ErrnoException, InterruptedException, JSONException {
            boolean ready = false;
            try {
                while (!mDisconnected && listener == sListener && access(context, false)) {
                    // The protocol allows no more input, including a half-close.
                    try {
                        if (Os.poll(socket, 0) != 0) {
                            return;
                        }
                    } catch (ErrnoException e) {
                        if (e.errno == OsConstants.EINTR) {
                            continue;
                        }
                        throw e;
                    }
                    boolean active = unlocked(context);
                    if (!ready) {
                        reset(active);
                        Wire.writeReply(out, event("ready").toString());
                        ready = true;
                    }
                    if (active) {
                        refresh(listener);
                    } else {
                        reset(false);
                    }
                    sendNext(context, listener, out);
                }
            } catch (RequestException | RuntimeException ignored) {
                // Fail closed on lost access or a failed system service.
            }
            Wire.writeReply(out, event("disconnected").toString());
        }

        private void sendNext(Context context, PublicNotifications listener, OutputStream out)
                throws InterruptedException, IOException, RequestException, JSONException {
            String key = null;
            Post post = null;
            String id;
            synchronized (this) {
                // Drain removals before new posts. Only previously sent IDs can enter this queue.
                if (!mRemoved.isEmpty()) {
                    id = mRemoved.remove();
                } else if (!mPending.isEmpty()) {
                    key = mPending.keySet().iterator().next();
                    post = mPending.get(key);
                    id = mSent.get(key);
                } else {
                    if (!mDisconnected && !mRankingChanged) {
                        wait(1_000);
                    }
                    return;
                }
            }
            if (post == null) {
                Wire.writeReply(out, event("removed").put("id", id).toString());
                return;
            }

            if (id == null) {
                id = UUID.randomUUID().toString();
            }
            String message = event("posted").put("id", id)
                    .put("package", post.packageName())
                    .put("label", label(context, post.packageName()))
                    .put("title", post.title()).put("text", post.text()).toString();
            boolean allowed = access(context, false) && unlocked(context)
                    && visible(key, listener.getCurrentRanking());
            synchronized (this) {
                // A remove, a more recent update or a disconnect can race the lookups above.
                if (mDisconnected || sListener != listener || mRankingChanged
                        || mPending.get(key) != post) {
                    return;
                }
                if (!allowed) {
                    update(key, null);
                    return;
                }
                mPending.remove(key);
                mSent.put(key, id);
            }
            Wire.writeReply(out, message);
        }
    }
}
