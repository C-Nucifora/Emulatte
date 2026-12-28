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
    private boolean mQueuedClick;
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
    // A restart can change the editor without changing the bytes published to the Mac.
    private A11yReader.Observation mObserved;
    // Invalidate focus requests and confirmations across a lock even if Android keeps the connection.
    private volatile Object mEditSession = new Object();
    /** This watch saw the field lose focus before the keyboard closed its connection. */
    private volatile Object mLostFocus;
    // A walk can run out of room before it gets to the field. Keep a new
    // identity after recovery so confirmations from before the gap stay expired.
    private record FocusGap(Object input, boolean resolved) {}
    private volatile FocusGap mGap;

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
                if (mEditSession == null) {
                    mEditSession = new Object();
                }
                if (mWaitingFor > 0 && A11yBudget.SHARED.canGrow(mWaitingFor)) {
                    schedule.request(SystemClock.elapsedRealtime());
                }
                long now = SystemClock.elapsedRealtime();
                A11ySchedule.Work work = schedule.take(now, mNeedsFresh);
                if (work == A11ySchedule.Work.NONE) {
                    schedule.await(SystemClock.elapsedRealtime(), IDLE_MS);
                    continue;
                }
                mNeedsFresh |= work == A11ySchedule.Work.REREAD;
                // A failed read can leave the cache stale without another read being due.
                // Only a live action can keep an edit or an early turn in the queue.
                boolean actionOnly = schedule.resting(now) || work == A11ySchedule.Work.EDIT;
                try (A11yBudget.Read room = A11yBudget.SHARED.new Read(actionOnly)) {
                    boolean entered = enter(room, in);
                    // A click picked up in the queue still needs its fresh read.
                    if (work == A11ySchedule.Work.EDIT && !room.admittedAction() && !mQueuedClick) {
                        continue;
                    }
                    if (!entered) {
                        schedule.request(SystemClock.elapsedRealtime());
                        continue;
                    }
                    if (room.reread()) {
                        mNeedsFresh = true;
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

    /** Capture only identities. A late confirmation must never refresh a replacement watch. */
    record Commit(int display, Object session, A11yEditor.Input input, FocusGap gap) {
        void confirmed() {
            A11yBridge bridge = A11yBridge.current();
            if (bridge == null) {
                return;
            }
            for (A11yWatch watch : bridge.watches) {
                if (watch.display == display && watch.mEditSession == session) {
                    watch.committed(this);
                    return;
                }
            }
        }
    }

    static Commit committing(A11yEditor editor, int display) {
        A11yEditor.Input input = editor == null ? null : editor.input(display);
        A11yBridge bridge = A11yBridge.current();
        if (input != null && bridge != null) {
            for (A11yWatch watch : bridge.watches) {
                if (watch.display == display) {
                    Commit edit = new Commit(display, watch.mEditSession, input, watch.gapFor(input));
                    if (watch.acceptsCommit(edit)) {
                        return edit;
                    }
                }
            }
        }
        return null;
    }

    private void committed(Commit edit) {
        synchronized (A11yBudget.SHARED) {
            if (!acceptsCommit(edit)) {
                return;
            }
            if (edit.input().requested) {
                schedule.laterCommit(() -> acceptsCommit(edit));
                return;
            }
            edit.input().requested = true;
            A11yBudget.Read room = mRoom;
            if (schedule.committed(() -> acceptsCommit(edit))
                    && room != null && room.canPromote()) {
                A11yBudget.SHARED.notifyAll();
            }
        }
    }

    private FocusGap gapFor(Object input) {
        FocusGap gap = mGap;
        return gap != null && gap.input() == input ? gap : null;
    }

    private boolean ownsSession(Object session) {
        return session != null && session == mEditSession && !mReplaced
                && mBridge == A11yBridge.current() && mBridge.ids == mIds
                && mBridge.watches.contains(this) && mDisplays.owns(display)
                && A11ySession.holdsGrant(mGrant);
    }

    private boolean acceptsCommit(Commit edit) {
        A11yEditor.Input input = edit.input();
        return ownsSession(edit.session())
                && edit.gap() == gapFor(input) && (edit.gap() == null || edit.gap().resolved())
                && mLostFocus != input && A11yEditor.current().input(display) == input;
    }

    private boolean acceptsFocus(int id, Object session) {
        A11yActions.Target target = mBridge.nodes.getOrDefault(display, Map.of()).get(id);
        return ownsSession(session) && target != null && target.watch() == mIdentity
                && target.focusSession() == session;
    }

    void focused(int id, Object session) {
        synchronized (A11yBudget.SHARED) {
            if (!acceptsFocus(id, session)) {
                return;
            }
            A11yBudget.Read room = mRoom;
            if (schedule.focused(() -> acceptsFocus(id, session))
                    && room != null && room.canPromote()) {
                A11yBudget.SHARED.notifyAll();
            }
        }
    }

    void clicked(long now, Object owner) {
        // A replacement still needs a fresh label. Only the watch that offered the action
        // can claim an earlier turn for it.
        synchronized (A11yBudget.SHARED) {
            A11yBudget.Read room = mRoom;
            if (schedule.clicked(now, owner == mIdentity) && room != null && room.canPromote()) {
                A11yBudget.SHARED.notifyAll();
            }
        }
    }

    private boolean enter(A11yBudget.Read room, FileInputStream in)
            throws InterruptedException, IOException, ErrnoException {
        mQueuedClick = false;
        mRoom = room;
        // One retry can use the entire space left after published screens. That
        // distinguishes contention from a screen that exceeds the budget by itself.
        long need = mRetry ? Long.MAX_VALUE : mLastReadBytes;
        while (!replaced()) {
            if (room.enter(IDLE_MS, mCache, mBridge::clearCache,
                    this::needsFresh, need, schedule)) {
                // The editor can disappear while waiting for memory or clearing the cache.
                return !replaced() && (room.admittedAction()
                        || !schedule.resting(SystemClock.elapsedRealtime()));
            }
            if (room.cancelled()) {
                return false;
            }
            if (A11ySession.closed(in, 0)) {
                throw new IOException("watch closed");
            }
            if (!canSend()) {
                mField = null;
                // A retry still needs fresh data, but the abandoned turn has expired.
                schedule.takeAction();
                return false;
            }
        }
        return false;
    }

    /** A lock or a rejected read can intervene between claiming the click and publishing. */
    private boolean needsFresh() {
        mQueuedClick |= schedule.takeClick();
        mNeedsFresh |= mQueuedClick;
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
        boolean allowed = isCurrent() && GuestApplication.sharingAllowed(mContext);
        if (!allowed) {
            mEditSession = null;
        }
        return allowed;
    }

    private void forget() {
        mEditSession = null;
        mGap = null;
        mObserved = null;
        mField = null;
        mAnnouncements.reset();
        schedule.takeAction();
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

    /** One observed focus, with no text, framework objects or chain of predecessors. */
    private record Field(int id, A11yReader.Editor editor, Object input) {
        // A changed link can renumber the same field. Masking marks alone survive
        // changes to the embedded window or accessibility connection.
        boolean sameEditor(Field other) {
            return other != null && input == other.input && editor.equals(other.editor);
        }
    }

    private record Reply(A11yJson.Body body, byte[] digest, A11yRead read,
            A11yAnnouncements.Update announcements, Map<Integer, A11yActions.Target> nodes,
            Field field) {}

    // A commit can arrive on a restarted connection before its first published
    // field. Only rule out the input this read began with, never a later one.
    private void observe(Object input, Field field, A11yReader reader, boolean cut,
            boolean keepPending) {
        if (input == null || mLostFocus == input) {
            return;
        }
        boolean known = mObserved != null && mObserved.input() == input;
        if (field != null) {
            if (known && !mObserved.editor().equals(field.editor())) {
                mLostFocus = input;
            }
            mObserved = reader.observation(input);
        } else if (!cut || reader.lostFocus(known ? mObserved : null)) {
            // We reached the old field or saw a different focus. A retry
            // cannot restore this input's claim even if focus moves back.
            mLostFocus = input;
        }
        if (cut && !keepPending && mLostFocus != input) {
            mGap = new FocusGap(input, false);
        }
    }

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

    /** Only a field that also survived pruning can confirm the Mac's focus. */
    private static A11yTree.Item focused(A11yTree.Snapshot tree, A11yReader.Editor editor) {
        if (editor == null || tree.focus() == null) {
            return null;
        }
        for (A11yTree.Item item : tree.nodes()) {
            if (item.id == tree.focus() && item.node.key.equals(editor.key())
                    && item.target.connection() == editor.connection()
                    && item.role.equals(editor.role())) {
                return item;
            }
        }
        return null;
    }

    /** Return before writing so even a blocked socket cannot keep the reader or its graph. */
    private Reply prepare(A11yBudget.Read room, A11ySchedule.Work work, FileInputStream in)
            throws IOException, ErrnoException {
        mWaitingFor = 0;
        // enter() checks after each wait. A cache clear can also block before the walk.
        if (room.fresh() && !canSend()) {
            mReadTook = 0;
            schedule.request(SystemClock.elapsedRealtime());
            return null;
        }
        if (room.fresh()) {
            schedule.startingFresh();
        }
        long started = SystemClock.uptimeMillis();
        mNextCheck = SystemClock.elapsedRealtime() + IDLE_MS;
        A11yReader reader = new A11yReader(mBridge, mIds, room, () -> cancelled(in));
        A11yRead read = schedule.begin(display, SystemClock.elapsedRealtime());
        Object input = read.input();
        A11yTree.Snapshot complete = reader.read(display, read, item -> number(item, read));
        mReadTook = 0;
        if (complete == null) {
            schedule.rejected(SystemClock.elapsedRealtime());
            return null;
        }
        // Even if this walk cannot be published, remember which field we
        // reached. A retry can preserve an edit only if it saw the whole field.
        boolean retry = reader.full() && room.retry();
        boolean connected = read.input() != null;
        A11yReader.Editor editor = connected ? reader.editor() : null;
        A11yTree.Item focus = focused(complete, editor);
        boolean whole = focus != null && !focus.truncated && !focus.node.partial;
        Field field = editor == null ? null : new Field(focus == null ? 0 : focus.id, editor, input);
        if (input != null && !connected) {
            mLostFocus = input;
        } else {
            observe(input, field, reader, complete.truncated(), retry && whole);
        }
        if (retry) {
            return null;
        }
        if (!whole || complete.truncated()) {
            field = null;
        }
        if (reader.full()) {
            room.clearForReply();
        }
        int previous = field != null && mField != null && mField.id() == focus.replacedLink
                && mField.sameEditor(field) ? mField.id() : 0;
        A11yJson.Encoded encoded = A11yJson.encode(complete, mReplyBytes, room, previous);
        if (room.retry()) {
            return null;
        }
        mLastReadBytes = room.required();
        room.cached();
        A11yTree.Snapshot snapshot = encoded.snapshot();
        if (!snapshot.truncated()) {
            read.complete(mEditSession);
        } else if (input != null && !complete.truncated()) {
            mGap = new FocusGap(input, false);
        }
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
            Object input = reply.read().input();
            Field observed = input == null ? null : reply.field();
            // Only a published, complete read can end a gap on this input.
            FocusGap gap = gapFor(input);
            if (observed != null && gap != null && !gap.resolved() && mLostFocus != input) {
                mGap = new FocusGap(input, true);
            }
            // An identical reread may disqualify an old field, but cannot establish
            // a new editor behind bytes the Mac received for a different one.
            if (reply.body() != null) {
                mField = observed;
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
