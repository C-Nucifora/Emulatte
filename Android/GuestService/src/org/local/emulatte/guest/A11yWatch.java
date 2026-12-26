package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.os.SystemClock;
import android.system.ErrnoException;

import org.json.JSONObject;

import java.io.FileInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** Streams one display's accessibility tree. The connection thread reads and sends it. */
final class A11yWatch {
    /** How often an idle watch checks the connection, the lock state and the display. */
    private static final long IDLE_MS = 1_000;

    final int display;
    final A11ySchedule schedule = new A11ySchedule(SystemClock.elapsedRealtime());

    private final Context mContext;
    private final Displays mDisplays;
    private final A11yBridge mBridge;
    private final String mGrant;
    private final OutputStream mOut;
    private final int mReplyBytes;
    private final A11yAnnouncements mAnnouncements = new A11yAnnouncements();
    private String mSent;
    private long mSeq;
    /**
     * When the last read started, and how long its reply took to prepare. Uptime stands still
     * while the guest is suspended, so a read cannot seem to have taken all night.
     */
    private long mReadStarted;
    private long mReadTook;
    /** What this watch last put in {@link A11yBridge#nodes}. */
    private Map<Integer, A11yNode> mNodes;

    private A11yWatch(Context context, Displays displays, A11yBridge bridge, String grant,
            int display, OutputStream out, int replyBytes) {
        mContext = context;
        mDisplays = displays;
        mBridge = bridge;
        mGrant = grant;
        this.display = display;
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
        long id = RequestHandler.requireInteger(request, "display");
        int display;
        try {
            display = displays.require(id);
        } catch (RequestException e) {
            // The Mac tries again after this code. Without one it would stop for good.
            throw new RequestException(e.getMessage(), "unavailable");
        }
        A11yWatch watch = new A11yWatch(context, displays, bridge, grant, display, out,
                replyBytes);
        bridge.watches.add(watch);
        try {
            watch.run(in);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException | ErrnoException ignored) {
            // A closed socket can have a partial frame. Never append an error reply.
        } finally {
            bridge.watches.remove(watch);
            if (watch.mNodes != null) {
                // Leaves the nodes of a newer watch on the same display.
                bridge.nodes.remove(display, watch.mNodes);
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
                A11ySchedule.Work work = schedule.take(SystemClock.elapsedRealtime());
                if (work == A11ySchedule.Work.NONE) {
                    schedule.await(SystemClock.elapsedRealtime(), IDLE_MS);
                    continue;
                }
                if (work == A11ySchedule.Work.REREAD) {
                    mBridge.clearCache();
                }
                mReadStarted = SystemClock.uptimeMillis();
                A11yReader reader = new A11yReader(mBridge);
                A11yRead read = schedule.begin(display, SystemClock.elapsedRealtime());
                A11yTree.Snapshot snapshot = reader.read(display, read);
                mReadTook = SystemClock.uptimeMillis() - mReadStarted;
                if (snapshot == null) {
                    schedule.rejected(SystemClock.elapsedRealtime());
                } else {
                    send(snapshot, read, work);
                }
                // An app that does not answer has cost a wait, not work, and nothing was read.
                boolean failed = snapshot == null || reader.anyHung();
                schedule.finished(SystemClock.elapsedRealtime(), failed ? 0 : mReadTook);
                if (reader.anyHung()) {
                    // An app can recover without an event.
                    schedule.changed(SystemClock.elapsedRealtime());
                }
            }
        } catch (RuntimeException ignored) {
            // Fail closed. An exception from Android can contain text from an app.
        }
        Wire.writeReply(mOut, A11yJson.event("disconnected"));
    }

    private boolean isCurrent() {
        return mDisplays.stillAllowed(display) && A11yBridge.current() == mBridge
                && A11ySession.allows(mContext, mGrant);
    }

    private boolean canSend() {
        return isCurrent() && GuestApplication.sharingAllowed(mContext);
    }

    private void forget() {
        mSent = null;
        mAnnouncements.reset();
        schedule.forgetEditor();
        mBridge.nodes.remove(display);
    }

    private void send(A11yTree.Snapshot complete, A11yRead read, A11ySchedule.Work work)
            throws IOException {
        A11yJson.Encoded encoded = A11yJson.encode(complete, mReplyBytes);
        // The Mac can only act on what it receives.
        A11yTree.Snapshot snapshot = encoded.snapshot();
        String body = encoded.body();
        // A Mac that is slow to take the reply costs the guest nothing.
        mReadTook = SystemClock.uptimeMillis() - mReadStarted;
        Map<Integer, A11yNode> nodes = new HashMap<>();
        List<A11yNode.Key> keys = new ArrayList<>();
        for (A11yTree.Item item : snapshot.nodes()) {
            nodes.put(item.id, item.node);
            keys.add(item.node.key);
        }
        // A lock, a session change or a different editor can invalidate a read.
        if (!canSend() || !read.accept(schedule, work, mBridge.ids, SystemClock.elapsedRealtime())) {
            schedule.forgetEditor();
            schedule.request(SystemClock.elapsedRealtime());
            return;
        }
        // The Mac can act on an element as soon as it reads the snapshot.
        mNodes = nodes;
        mBridge.nodes.put(display, nodes);
        mBridge.ids.shown(display, keys);
        if (!body.equals(mSent)) {
            Wire.writeReply(mOut, A11yJson.snapshot(++mSeq, body));
            mSent = body;
        }
        mAnnouncements.send(snapshot, announcement -> {
            // A write can wait for a slow Mac for any length of time.
            if (!canSend() || !read.current()) {
                schedule.request(SystemClock.elapsedRealtime());
                return false;
            }
            Wire.writeReply(mOut, A11yJson.announce(announcement));
            return true;
        });
    }
}
