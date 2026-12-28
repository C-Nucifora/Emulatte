package org.local.emulatte.guest;

import android.accessibilityservice.AccessibilityService;
import android.content.Context;
import android.content.Intent;
import android.os.SystemClock;
import android.util.Log;
import android.view.Display;
import android.view.accessibility.AccessibilityEvent;

import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;

/**
 * Android's side of the VoiceOver bridge. {@link A11ySession} turns it on for the life of one
 * connection. Events only say that something changed. Their content is never read or logged.
 */
public final class A11yBridge extends AccessibilityService {
    /** Events that say nothing about the content or place of a view. */
    private static final int IGNORED_EVENTS = AccessibilityEvent.TYPE_VIEW_HOVER_ENTER
            | AccessibilityEvent.TYPE_VIEW_HOVER_EXIT
            | AccessibilityEvent.TYPE_TOUCH_EXPLORATION_GESTURE_START
            | AccessibilityEvent.TYPE_TOUCH_EXPLORATION_GESTURE_END
            | AccessibilityEvent.TYPE_GESTURE_DETECTION_START
            | AccessibilityEvent.TYPE_GESTURE_DETECTION_END
            | AccessibilityEvent.TYPE_TOUCH_INTERACTION_START
            | AccessibilityEvent.TYPE_TOUCH_INTERACTION_END
            | AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED;

    private static final String TAG = "EmulatteGuestService";
    private static final Object LOCK = new Object();
    /** Change under LOCK and the affected watches lock. Registration already holds watches. */
    private static volatile A11yBridge sBridge;

    volatile A11yIds ids;
    volatile A11yBudget.Cache cache = A11yBudget.SHARED.new Cache();
    final Set<A11yWatch> watches = new CopyOnWriteArraySet<>();
    /** By display, the nodes of the last snapshot sent, by ID. */
    final Map<Integer, Map<Integer, A11yActions.Target>> nodes = new ConcurrentHashMap<>();

    /** Returns null if there is no session, even if Android has yet to disconnect the service. */
    static A11yBridge current() {
        return A11ySession.isOpen() ? sBridge : null;
    }

    static A11yBridge require(Context context, String grant) throws RequestException {
        A11yBridge bridge = current();
        if (bridge == null || !A11ySession.allows(context, grant)) {
            throw new RequestException("Android's accessibility bridge is off.", "disabled");
        }
        return bridge;
    }

    /** Waits until the service is connected, or gone. Returns false if the time runs out. */
    static boolean await(boolean connected, long timeoutMillis) throws InterruptedException {
        long deadline = SystemClock.elapsedRealtime() + timeoutMillis;
        synchronized (LOCK) {
            while ((sBridge != null) != connected) {
                long left = deadline - SystemClock.elapsedRealtime();
                if (left <= 0) {
                    return false;
                }
                LOCK.wait(left);
            }
            return true;
        }
    }

    /** Asks Android itself to turn the service off if it is still connected. Must not throw. */
    static void shutDown() {
        A11yBridge bridge;
        synchronized (LOCK) {
            bridge = sBridge;
        }
        try {
            if (bridge != null) {
                bridge.disableSelf();
            }
        } catch (RuntimeException e) {
            Log.e(TAG, "accessibility bridge stayed on: " + e.getClass().getSimpleName());
        }
    }

    @Override
    protected void onServiceConnected() {
        // Someone can turn the service on in Android's settings, and Android can connect it after a
        // session has given up. It must not stay on without a session.
        if (A11ySession.refuse(this::disableSelf)) {
            return;
        }
        synchronized (LOCK) {
            if (sBridge != null && sBridge != this) {
                sBridge.retireConnection();
            }
            // One registration epoch per connection, even if Android rebinds this object.
            synchronized (watches) {
                retireWatches();
                cache = A11yBudget.SHARED.new Cache();
                ids = A11yIds.forSession();
                sBridge = this;
            }
            LOCK.notifyAll();
        }
    }

    @Override
    public boolean onUnbind(Intent intent) {
        disconnect();
        return false;
    }

    @Override
    public void onDestroy() {
        disconnect();
        super.onDestroy();
    }

    private void disconnect() {
        synchronized (LOCK) {
            retireConnection();
            LOCK.notifyAll();
        }
    }

    /** Called under LOCK. A late unbind must leave a replacement bridge alone. */
    private void retireConnection() {
        synchronized (watches) {
            if (sBridge == this) {
                sBridge = null;
            }
            retireWatches();
        }
    }

    /** Called under watches, before another connection can publish actions. */
    private void retireWatches() {
        nodes.clear();
        for (A11yWatch watch : watches) {
            watch.revoke();
        }
        cache.disconnect();
        if (ids != null) {
            ids.disconnect();
        }
    }

    /** A keyboard change need not produce an accessibility event. */
    static void editorChanged(A11yEditor previous) {
        A11yBridge bridge;
        synchronized (LOCK) {
            bridge = sBridge;
        }
        if (bridge != null) {
            long now = SystemClock.elapsedRealtime();
            boolean wakeBudget = false;
            for (A11yWatch watch : bridge.watches) {
                A11yEditor.State state = A11yEditor.current().on(watch.display);
                A11yEditor.State before = previous.on(watch.display);
                if (before != state) {
                    watch.schedule.editorChanged(now);
                    wakeBudget |= before == A11yEditor.State.NONE;
                } else if (state != A11yEditor.State.NONE) {
                    // A restart can be the same password or the next one. Match it before
                    // another field takes focus, without discarding an agreeing read.
                    watch.schedule.request(now);
                }
            }
            // A password editor invalidates focus even before an input connection exists.
            // Wake readers it held back only after releasing the schedule locks.
            if (wakeBudget) {
                synchronized (A11yBudget.SHARED) {
                    A11yBudget.SHARED.notifyAll();
                }
            }
        }
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent event) {
        if ((event.getEventType() & IGNORED_EVENTS) != 0) {
            return;
        }
        int display = event.getDisplayId();
        long now = SystemClock.elapsedRealtime();
        for (A11yWatch watch : watches) {
            if (display == watch.display || display == Display.INVALID_DISPLAY) {
                watch.schedule.changed(now);
            }
        }
    }

    @Override
    public void onInterrupt() {}

    /** Returns the node behind an ID the Mac has seen on this display. */
    A11yActions.Target find(long display, long id) throws RequestException {
        A11yActions.Target node = null;
        if (display == (int) display && id == (int) id) {
            node = nodes.getOrDefault((int) display, Map.of()).get((int) id);
        }
        if (node == null || !node.current()) {
            throw stale();
        }
        return node;
    }

    static RequestException stale() {
        return new RequestException("Android no longer shows that element.", "stale");
    }
}
