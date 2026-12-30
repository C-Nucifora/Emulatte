package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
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
import java.util.ArrayList;
import java.util.List;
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

    private static void requireAccess(Context context) throws RequestException {
        if (!access(context, false)) {
            throw new RequestException(
                    "Allow notification access for Emulatte Guest Service first.", "revoked");
        }
    }

    static void watch(Context context, FileInputStream in, OutputStream out)
            throws IOException, RequestException, JSONException {
        requireAccess(context);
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

        Watch watch = new Watch(in);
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
            watch.mMirror.disconnect();
            listener.mWatches.remove(watch);
            context.unregisterReceiver(watch);
        }
    }

    private static final String UNLOCK_REQUIRED = "Unlock Android to use notifications.";

    private static RequestException stale() {
        return new RequestException("This notification is no longer available.", "stale");
    }

    private static RequestException refused() {
        return new RequestException("Android declined the notification request.", "refused");
    }

    private record Action(PublicNotifications listener, Watch watch, String id,
            NotificationMirror.Target target, StatusBarNotification notification) {
        void check() throws RequestException {
            if (listener != sListener || !access(listener, false) || !watch.connected()
                    || !target.equals(watch.mMirror.find(id))) {
                throw stale();
            }
            GuestApplication.sharingState(listener).require(UNLOCK_REQUIRED);
        }

        void cancel() throws RequestException {
            if (!notification.isClearable() || notification.isNonDismissable()) {
                throw refused();
            }
            List<NotificationMirror.Target> posts = cancelledPosts();
            check();
            if (!watch.mMirror.mayCancel(target, posts)) {
                throw refused();
            }
            listener.cancelNotification(target.key());
        }

        private List<NotificationMirror.Target> cancelledPosts() throws RequestException {
            if ((notification.getNotification().flags & Notification.FLAG_GROUP_SUMMARY) == 0) {
                return List.of(target);
            }
            List<NotificationMirror.Target> posts = new ArrayList<>();
            // TRIM_LIGHT includes the key and post time without the full content.
            StatusBarNotification[] active = listener.getActiveNotifications(TRIM_LIGHT);
            RankingMap rankings = listener.getCurrentRanking();
            for (StatusBarNotification other : active) {
                if (target.packageName().equals(other.getPackageName())
                        && notification.getGroupKey().equals(other.getGroupKey())) {
                    // A private replacement can reuse the key and millisecond timestamp.
                    Notification current = other.getNotification();
                    if (!NotificationMirror.shareable(current.visibility, current.flags)
                            || !visible(other.getKey(), rankings)) {
                        throw refused();
                    }
                    posts.add(new NotificationMirror.Target(
                            other.getKey(), other.getPackageName(), other.getPostTime()));
                }
            }
            return posts;
        }
    }

    /** Look up only a key we sent and check the current Android copy before acting on it. */
    private static Action resolve(Context context, String id) throws RequestException {
        GuestApplication.sharingState(context).require(UNLOCK_REQUIRED);
        PublicNotifications listener = sListener;
        if (listener == null || !access(context, false)) {
            throw stale();
        }
        for (Watch watch : listener.mWatches) {
            NotificationMirror.Target target = watch.mMirror.find(id);
            if (target == null) {
                continue;
            }
            StatusBarNotification[] found = listener.getActiveNotifications(
                    new String[] {target.key()});
            if (found == null || found.length != 1) {
                throw stale();
            }
            StatusBarNotification sbn = found[0];
            if (!target.key().equals(sbn.getKey())
                    || !target.packageName().equals(sbn.getPackageName())
                    || target.time() != sbn.getPostTime()
                    || publicPost(sbn, listener.getCurrentRanking()) == null) {
                throw stale();
            }
            return new Action(listener, watch, id, target, sbn);
        }
        throw stale();
    }

    static void dismiss(Context context, String id) throws RequestException {
        try {
            resolve(context, id).cancel();
        } catch (RuntimeException e) {
            throw refused();
        }
    }

    static void open(Context context, Apps apps, Displays displays, String id,
            String packageName, String activity, long display) throws RequestException {
        try {
            Action action = resolve(context, id);
            if (!action.target().packageName().equals(packageName)) {
                throw refused();
            }
            Notification notification = action.notification().getNotification();
            PendingIntent intent = notification.contentIntent;
            if (intent == null) {
                action.check();
                apps.launch(displays, packageName, activity, display);
            } else {
                int displayId = displays.require(display);
                ActivityOptions options = ActivityOptions.makeBasic()
                        .setLaunchDisplayId(displayId)
                        .setCallerDisplayId(displayId)
                        .setPendingIntentBackgroundActivityStartMode(
                                ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOW_ALWAYS);
                action.check();
                // Passing the service context would reset the caller display to display 0.
                intent.send(options.toBundle());
            }
            // The listener must handle AUTO_CANCEL. The app may already have replaced the post.
            if ((notification.flags & Notification.FLAG_AUTO_CANCEL) != 0) {
                try {
                    Action current = resolve(context, id);
                    if (current.target().equals(action.target())) {
                        current.cancel();
                    }
                } catch (RequestException | RuntimeException ignored) {
                    // The click succeeded. Never ask the Mac to retry it.
                }
            }
        } catch (PendingIntent.CanceledException | RuntimeException e) {
            // Pending intent errors can contain private app data.
            throw refused();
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
            watch.mMirror.disconnect();
        }
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn, RankingMap rankings) {
        if (sListener != this || mWatches.isEmpty()) {
            return;
        }
        // Avoid reading extras for a locked or inactive user. An ineligible
        // update must still retract any previously mirrored version.
        NotificationMirror.Post post = null;
        for (Watch watch : mWatches) {
            if (watch.mMirror.accepts(sbn.getPostTime())) {
                if (!checkUnlocked(this)) {
                    return;
                }
                post = publicPost(sbn, rankings);
                break;
            }
        }
        for (Watch watch : mWatches) {
            watch.mMirror.update(sbn.getKey(), post);
        }
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankings) {
        for (Watch watch : mWatches) {
            watch.mMirror.update(sbn.getKey(), null);
        }
    }

    @Override
    public void onNotificationRankingUpdate(RankingMap rankings) {
        for (Watch watch : mWatches) {
            watch.mMirror.rankingChanged(key -> visible(key, rankings));
        }
    }

    private static NotificationMirror.Post publicPost(
            StatusBarNotification sbn, RankingMap rankings) {
        try {
            UserHandle user = Process.myUserHandle();
            Notification n = sbn.getNotification();
            if (!user.equals(sbn.getUser())
                    || !user.equals(UserHandle.getUserHandleForUid(sbn.getUid()))
                    || !NotificationMirror.shareable(n.visibility, n.flags)
                    || !visible(sbn.getKey(), rankings)) {
                return null;
            }
            // Never fall back to publicVersion, expanded text, messages, intents or other extras.
            String title = NotificationMirror.clean(plainText(n.extras, Notification.EXTRA_TITLE),
                    GuestLimits.ALERT_TITLE, false);
            String text = NotificationMirror.clean(plainText(n.extras, Notification.EXTRA_TEXT),
                    GuestLimits.ALERT_TEXT, true);
            if (!title.isBlank() || !text.isBlank()) {
                return new NotificationMirror.Post(
                        sbn.getPostTime(), sbn.getPackageName(), title, text);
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
            if (rankings == null || !rankings.getRanking(key, ranking)) {
                return false;
            }
            NotificationChannel channel = ranking.getChannel();
            return channel != null && NotificationMirror.visible(
                    ranking.isSuspended(), ranking.hasSensitiveContent(), ranking.getImportance(),
                    channel.getImportance(), channel.getLockscreenVisibility(),
                    ranking.getLockscreenVisibilityOverride());
        } catch (RuntimeException ignored) {
            return false;
        }
    }

    private boolean checkUnlocked(Context context) {
        long check = NotificationMirror.beforeLockCheck();
        if (GuestApplication.sharingAllowed(context)) {
            return true;
        }
        // Another watch can miss a brief lock while looking up a package or waiting to send.
        for (Watch watch : mWatches) {
            watch.mMirror.pause(check);
        }
        return false;
    }

    private static String label(Context context, String packageName) {
        PackageManager pm = context.getPackageManager();
        try {
            String label = pm.getApplicationInfo(
                    packageName, PackageManager.ApplicationInfoFlags.of(0)).loadLabel(pm).toString();
            return NotificationMirror.clean(label, GuestLimits.ALERT_LABEL, false);
        } catch (PackageManager.NameNotFoundException | RuntimeException ignored) {
            return packageName;
        }
    }

    private static JSONObject event(String name) throws JSONException {
        return new JSONObject().put("v", RequestHandler.VERSION).put("ok", true).put("event", name);
    }

    /** The connection thread handles package lookups, ranking refreshes and socket I/O. */
    private static final class Watch extends BroadcastReceiver {
        private final NotificationMirror mMirror = new NotificationMirror();
        private final FileInputStream mInput;

        Watch(FileInputStream input) {
            mInput = input;
        }

        // A closed watch can still be waiting for its next idle check.
        boolean connected() {
            try {
                StructPollfd socket = new StructPollfd();
                socket.fd = mInput.getFD();
                socket.events = (short) OsConstants.POLLIN;
                return Os.poll(new StructPollfd[] {socket}, 0) == 0;
            } catch (IOException | ErrnoException ignored) {
                return false;
            }
        }

        @Override
        public void onReceive(Context context, Intent intent) {
            // Discard work that straddled a lock or user switch, even between idle checks.
            String action = intent.getAction();
            mMirror.reset(Intent.ACTION_USER_PRESENT.equals(action)
                    || Intent.ACTION_USER_FOREGROUND.equals(action));
        }

        private void refresh(PublicNotifications listener) {
            NotificationMirror.Review[] reviews = mMirror.refresh();
            if (reviews.length == 0) {
                return;
            }
            RankingMap rankings = listener.getCurrentRanking();
            for (NotificationMirror.Review review : reviews) {
                if (!visible(review.key(), rankings)) {
                    mMirror.retract(review);
                }
            }
        }

        void stream(Context context, PublicNotifications listener,
                StructPollfd[] socket, OutputStream out)
                throws IOException, ErrnoException, InterruptedException, JSONException {
            boolean ready = false;
            JSONObject end = event("disconnected");
            try {
                while (true) {
                    // A listener disconnect can mean either a restart or a revoked grant.
                    requireAccess(context);
                    if (mMirror.disconnected() || listener != sListener) {
                        break;
                    }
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
                    boolean active = listener.checkUnlocked(context);
                    if (!ready) {
                        // Android may have rebound the same listener during the lock check.
                        if (listener != sListener || !mMirror.reset(active)) {
                            continue;
                        }
                        Wire.writeReply(out, event("ready").toString());
                        ready = true;
                    }
                    if (active) {
                        refresh(listener);
                    }
                    sendNext(context, listener, out);
                }
            } catch (RequestException e) {
                end.put("code", e.getCode());
            } catch (RuntimeException ignored) {
                // Fail closed on a failed system service.
            }
            Wire.writeReply(out, end.toString());
        }

        private void sendNext(Context context, PublicNotifications listener, OutputStream out)
                throws InterruptedException, IOException, RequestException, JSONException {
            NotificationMirror.Next next = mMirror.next(1_000);
            if (next == null) {
                return;
            }
            String id = next.id();
            NotificationMirror.Post post = next.post();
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
            requireAccess(context);
            if (!listener.checkUnlocked(context)) {
                return;
            }
            boolean allowed = visible(next.key(), listener.getCurrentRanking());
            synchronized (mMirror) {
                if (sListener != listener || !mMirror.commit(next.key(), post, id, allowed)) {
                    return;
                }
            }
            Wire.writeReply(out, message);
        }
    }
}
