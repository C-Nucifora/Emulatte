package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructTimeval;
import android.view.accessibility.AccessibilityNodeInfo;

import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** Streams one display's accessibility tree. The connection thread reads and sends it. */
final class A11yWatch {
    /** How often an idle watch checks the connection, the lock state and the display. */
    private static final long IDLE_MS = 1_000;

    private static final long WRITE_TIMEOUT_MS = 5_000;

    final int display;
    final A11ySchedule schedule = new A11ySchedule(SystemClock.elapsedRealtime());

    private final Context mContext;
    private final Displays mDisplays;
    private final A11yBridge mBridge;
    private final A11yIds mIds;
    // Distinguish a replacement watch without letting an action retain the old watch.
    private final Object mIdentity = new Object();
    private final A11yBudget.Cache mCache;
    private volatile boolean mReplaced;
    private volatile A11yBudget.Read mRoom;
    private boolean mRetry;
    private boolean mNeedsFresh;
    private long mKept;
    private long mWaitingFor;
    private final String mGrant;
    private final FileDescriptor mSocket;
    private final OutputStream mOut;
    private final int mReplyBytes;
    private final A11yAnnouncements mAnnouncements = new A11yAnnouncements();
    private byte[] mSent;
    private long mSeq;
    private long mNextCheck;
    private long mReadTook;
    private long mLastReadBytes;
    /** What this watch last put in {@link A11yBridge#nodes}. */
    private Map<Integer, A11yActions.Target> mNodes;
    private Field mField;

    private A11yWatch(Context context, Displays displays, A11yBridge bridge, String grant,
            int display, FileDescriptor socket, OutputStream out, int replyBytes) {
        mContext = context;
        mDisplays = displays;
        mBridge = bridge;
        mIds = bridge.ids;
        mCache = bridge.cache;
        mGrant = grant;
        this.display = display;
        mSocket = socket;
        mOut = out;
        mReplyBytes = replyBytes;
    }

    static void stream(Context context, Displays displays, JSONObject request,
            FileInputStream in, OutputStream out) throws RequestException {
        stream(context, displays, request, in, out, GuestLimits.REPLY_BYTES);
    }

    /** {@code replyBytes} is the largest snapshot to send. */
    static void stream(Context context, Displays displays, JSONObject request,
            FileInputStream in, OutputStream out, int replyBytes) throws RequestException {
        String grant = RequestHandler.requireString(request, "grant");
        A11yBridge bridge = A11yBridge.require(context, grant);
        A11yIds ids = bridge.ids;
        long id = RequestHandler.requireInteger(request, "display");
        int display;
        try {
            display = displays.require(id);
        } catch (RequestException e) {
            // The Mac tries again after this code. Without one it would stop for good.
            throw new RequestException(e.getMessage(), "unavailable");
        }
        FileDescriptor socket;
        try {
            socket = in == null ? null : in.getFD();
            if (socket != null) {
                Os.setsockoptTimeval(socket, OsConstants.SOL_SOCKET, OsConstants.SO_SNDTIMEO,
                        StructTimeval.fromMillis(WRITE_TIMEOUT_MS));
            }
        } catch (IOException | ErrnoException e) {
            throw new RequestException("Cannot start the accessibility watch.", "unavailable");
        }
        A11yWatch watch;
        synchronized (bridge.watches) {
            if (bridge != A11yBridge.current() || ids != bridge.ids) {
                throw new RequestException("Android reconnected accessibility.", "unavailable");
            }
            watch = new A11yWatch(context, displays, bridge, grant, display, socket, out,
                    replyBytes);
            for (A11yWatch previous : bridge.watches) {
                if (previous.display == display) {
                    previous.revoke();
                    if (bridge.nodes.get(display) == previous.mNodes) {
                        bridge.nodes.remove(display);
                        previous.mIds.shown(display, List.of());
                    }
                }
            }
            bridge.watches.add(watch);
        }
        try {
            watch.run(in);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | ErrnoException ignored) {
            // A closed socket can have a partial frame. Never append an error reply.
        } finally {
            synchronized (bridge.watches) {
                bridge.watches.remove(watch);
                watch.forget();
            }
        }
    }

    /** Hold watches through shutdown so the server cannot close and reuse this descriptor. */
    void revoke() {
        if (mReplaced) {
            return;
        }
        mReplaced = true;
        A11yBudget.Read room = mRoom;
        if (room != null) {
            room.cancel();
        }
        schedule.wake();
        if (mSocket != null) {
            try {
                Os.shutdown(mSocket, OsConstants.SHUT_RDWR);
            } catch (ErrnoException | RuntimeException ignored) {
                // The peer may already have closed the watch.
            }
        }
    }

    private void run(FileInputStream in) throws IOException, ErrnoException, InterruptedException {
        Wire.writeReply(mOut, A11yJson.event("ready"));
        try {
            boolean locked = false;
            DisplayManager displays = mContext.getSystemService(DisplayManager.class);
            while (isCurrent() && displays.getDisplay(display) != null) {
                if (A11ySession.closed(in, 0)) {
                    return;
                }
                if (!GuestApplication.sharingAllowed(mContext)) {
                    if (!locked) {
                        locked = true;
                        forget();
                        Wire.writeReply(mOut, A11yJson.event("locked"));
                    }
                    schedule.pause(IDLE_MS);
                    continue;
                }
                if (locked) {
                    locked = false;
                    schedule.request(SystemClock.elapsedRealtime());
                }
                if (mWaitingFor > 0 && A11yBudget.SHARED.canGrow(mWaitingFor)) {
                    schedule.request(SystemClock.elapsedRealtime());
                }
                A11ySchedule.Work work = schedule.take(SystemClock.elapsedRealtime(), mNeedsFresh);
                if (work == A11ySchedule.Work.NONE) {
                    schedule.await(SystemClock.elapsedRealtime(), IDLE_MS);
                    continue;
                }
                mNeedsFresh |= work == A11ySchedule.Work.REREAD;
                try (A11yBudget.Read room = A11yBudget.SHARED.new Read()) {
                    if (!enter(room, in)) {
                        schedule.request(SystemClock.elapsedRealtime());
                        continue;
                    }
                    if (room.reread()) {
                        work = A11ySchedule.Work.REREAD;
                    }
                    Reply reply = prepare(room, work, in);
                    mRetry = room.retry();
                    if (mRetry) {
                        // Return the partial tree, rest and rejoin the end of the queue.
                        schedule.request(SystemClock.elapsedRealtime());
                    }
                    if (reply == null) {
                        mField = null;
                    } else {
                        room.sending(reply.body() != null);
                        if (deliver(reply)) {
                            mKept = room.publish();
                            mNeedsFresh = false;
                            schedule.delivered(SystemClock.elapsedRealtime());
                        } else {
                            schedule.rejected(SystemClock.elapsedRealtime());
                            mReadTook = 0;
                        }
                    }
                } finally {
                    mRoom = null;
                }
                schedule.finished(SystemClock.elapsedRealtime(), mReadTook);
            }
        } catch (RuntimeException ignored) {
            // Fail closed. An exception from Android can contain text from an app.
        }
        Wire.writeReply(mOut, A11yJson.event("disconnected"));
    }

    private boolean enter(A11yBudget.Read room, FileInputStream in)
            throws InterruptedException, IOException, ErrnoException {
        mRoom = room;
        // One retry can use the entire space left after published screens. That
        // distinguishes contention from a screen that exceeds the budget by itself.
        long need = mRetry ? Long.MAX_VALUE : mLastReadBytes;
        while (!replaced()) {
            if (room.enter(IDLE_MS, mCache, mBridge::clearCache,
                    this::needsFresh, need)) {
                return !replaced();
            }
            if (A11ySession.closed(in, 0)) {
                throw new IOException("watch closed");
            }
            if (!canSend()) {
                mField = null;
                return false;
            }
        }
        return false;
    }

    /** A lock or a rejected read can intervene between claiming the click and publishing. */
    private boolean needsFresh() {
        mNeedsFresh |= schedule.takeClick();
        return mNeedsFresh;
    }

    private boolean replaced() {
        return mReplaced || mBridge.ids != mIds || Thread.currentThread().isInterrupted();
    }

    /** Recheck a slow walk between platform calls, including after Android's five-second wait. */
    private boolean cancelled(FileInputStream in) {
        if (replaced()) {
            return true;
        }
        long now = SystemClock.elapsedRealtime();
        if (now < mNextCheck) {
            return false;
        }
        mNextCheck = now + IDLE_MS;
        try {
            return (in != null && A11ySession.closed(in, 0)) || !canSend();
        } catch (IOException | ErrnoException e) {
            return true;
        }
    }

    private boolean isCurrent() {
        return !replaced() && mDisplays.stillAllowed(display) && A11yBridge.current() == mBridge
                && A11ySession.allows(mContext, mGrant);
    }

    private boolean canSend() {
        return isCurrent() && GuestApplication.sharingAllowed(mContext);
    }

    private void forget() {
        mField = null;
        mAnnouncements.reset();
        schedule.forgetEditor();
        mSent = null;
        synchronized (mBridge.watches) {
            // Equal maps can belong to two different watches. Compare their identities.
            if (mNodes != null && mBridge.nodes.get(display) == mNodes) {
                mBridge.nodes.remove(display);
                mIds.shown(display, List.of());
            }
            mNodes = null;
        }
        A11yBudget.SHARED.forget(mKept);
        mKept = 0;
    }

    /** One published focus, with no text, framework objects or chain of predecessors. */
    private record Field(int id, A11yNode.Mark mark, String role, Object input) {}

    private record Reply(A11yJson.Body body, byte[] digest, A11yRead read,
            A11yAnnouncements.Update announcements, Map<Integer, A11yActions.Target> nodes,
            Field field) {}

    /** The Mac queues a link by node number and position. Never reuse that pair for a new link. */
    private int number(A11yTree.Item item, A11yRead read) {
        A11yNode node = item.node;
        int connection = node.handle instanceof AccessibilityNodeInfo info
                ? info.getConnectionId() : -1;
        A11yActions.Target target = A11yActions.Target.from(node, connection, mIdentity, read);
        item.target = target;
        A11yIds.Numbered old = mIds.known(node.key);
        if (old == null || old.connection() != connection) {
            return mIds.reserve();
        }
        if (old.linked() || target.paragraph() != null) {
            A11yActions.Target before = mNodes == null ? null : mNodes.get(old.id());
            if (!target.equals(before)) {
                if (before != null && before.connection() == connection
                        && before.key().equals(node.key)) {
                    item.replacedLink = old.id();
                }
                return mIds.reserve();
            }
        }
        return old.id();
    }

    /** A window can remember focus after losing it. Require a single visible input focus. */
    private static A11yTree.Item focused(A11yTree.Snapshot tree) {
        if (tree.truncated() || tree.focus() == null) {
            return null;
        }
        A11yTree.Item window = null;
        for (A11yTree.Item root : tree.roots()) {
            if (root.node.focused) {
                if (window != null) {
                    return null;
                }
                window = root;
            }
        }
        if (window == null) {
            return null;
        }
        A11yTree.Item field = null;
        for (A11yTree.Item item : tree.nodes()) {
            A11yNode node = item.node;
            // A WebView can report focus along with its editor. Only separate branches compete.
            if (node.isWindow() || !node.focused || item.hasFocusedDescendant
                    || node.key.window() != window.node.key.window()) {
                continue;
            }
            if (field != null || item.id != tree.focus() || !A11yRole.isField(item.role)
                    || !node.editable || !node.enabled || !node.visible || node.isSecret()
                    || node.dataSensitive || node.partial || item.truncated
                    || item.target.connection() < 0) {
                return null;
            }
            field = item;
        }
        return field;
    }

    /** Return before writing so even a blocked socket cannot keep the reader or its graph. */
    private Reply prepare(A11yBudget.Read room, A11ySchedule.Work work, FileInputStream in)
            throws IOException, ErrnoException {
        mWaitingFor = 0;
        long started = SystemClock.uptimeMillis();
        mNextCheck = SystemClock.elapsedRealtime() + IDLE_MS;
        A11yReader reader = new A11yReader(mBridge, mIds, room, () -> cancelled(in));
        A11yRead read = schedule.begin(display, SystemClock.elapsedRealtime());
        A11yTree.Snapshot complete = reader.read(display, read, item -> number(item, read));
        mReadTook = 0;
        if (complete == null) {
            schedule.rejected(SystemClock.elapsedRealtime());
            return null;
        }
        if (reader.full()) {
            if (room.retry()) {
                return null;
            }
            room.clearForReply();
        }
        Object input = read.input();
        A11yTree.Item focus = input == null ? null : focused(complete);
        Field field = focus == null ? null : new Field(focus.id, focus.node.mark, focus.role, input);
        int previous = field != null && mField != null && mField.id() == focus.replacedLink
                && mField.input() == input && mField.mark().equals(field.mark())
                && mField.role().equals(field.role()) ? mField.id() : 0;
        A11yJson.Encoded encoded = A11yJson.encode(complete, mReplyBytes, room, previous);
        if (room.retry()) {
            return null;
        }
        mLastReadBytes = room.required();
        room.cached();
        A11yTree.Snapshot snapshot = encoded.snapshot();
        A11yJson.Body body = encoded.data();
        if (body.hasPreviousField()) {
            read.requireInput();
        }
        byte[] digest = body.digest();
        Map<Integer, A11yActions.Target> nodes = new HashMap<>();
        A11yAnnouncements.Update announcements = mAnnouncements.prepare(snapshot);
        // Map entries, keys, action targets and live window IDs, plus their variable data.
        long kept = 1024L + 320L * snapshot.nodes().size() + announcements.bytes();
        for (A11yTree.Item item : snapshot.nodes()) {
            A11yActions.Target target = item.target;
            nodes.put(item.id, target);
            if (target.paragraph() != null) {
                kept += 64L + 8L * target.links();
            }
        }
        if (in != null && A11ySession.closed(in, 0)) {
            throw new IOException("watch closed");
        }
        if (!room.retain(kept, mKept)) {
            // Reconsider on a change (the screen may shrink) or once the growth fits.
            mWaitingFor = Math.max(0, kept - mKept);
            schedule.forgetEditor();
            return null;
        }
        if (!canSend() || !read.accept(schedule, work, mIds, SystemClock.elapsedRealtime())) {
            schedule.forgetEditor();
            schedule.request(SystemClock.elapsedRealtime());
            return null;
        }
        if (reader.anyHung()) {
            schedule.changed(SystemClock.elapsedRealtime());
        } else {
            mReadTook = SystemClock.uptimeMillis() - started;
        }
        return new Reply(Arrays.equals(digest, mSent) ? null : body, digest, read, announcements,
                nodes, snapshot.truncated() ? null : field);
    }

    private boolean deliver(Reply reply) throws IOException {
        if (!canSend()) {
            forget();
            return false;
        }
        if (!reply.read().current()) {
            // No bytes left the guest. The Mac still has the previous actions,
            // but this rejected read breaks the chain of focused editors.
            mField = null;
            return false;
        }
        if (!send(reply)) {
            // The new frame may already be visible. Neither set of actions is safe.
            forget();
            return false;
        }
        return true;
    }

    private boolean send(Reply reply) throws IOException {
        if (reply.body() != null) {
            reply.body().write(mOut, ++mSeq);
        }
        // Publish as soon as the whole frame is written, before any further Binder calls.
        // Identical wire bytes can still hide a newly complete editable value.
        synchronized (mBridge.watches) {
            if (replaced() || A11yBridge.current() != mBridge || !mDisplays.owns(display)
                    || !reply.read().current()) {
                return false;
            }
            mNodes = reply.nodes();
            mBridge.nodes.put(display, mNodes);
            mSent = reply.digest();
        }
        // Each action also checks the live grant, display and lock around its refresh.
        if (!canSend() || !reply.read().current()) {
            return false;
        }
        synchronized (mBridge.watches) {
            if (replaced() || !reply.read().current()) {
                return false;
            }
            mIds.publish(display, mNodes);
            // An identical reread may disqualify an old field, but cannot establish
            // a new editor behind bytes the Mac received for a different one.
            if (reply.body() != null) {
                mField = reply.read().input() == null ? null : reply.field();
            } else if (mField != null && !mField.equals(reply.field())) {
                mField = null;
            }
        }
        mAnnouncements.send(reply.announcements(), announcement -> {
            if (!canSend() || !reply.read().current()) {
                mField = null;
                schedule.request(SystemClock.elapsedRealtime());
                return false;
            }
            Wire.writeReply(mOut, A11yJson.announce(announcement));
            return true;
        });
        return true;
    }
}
