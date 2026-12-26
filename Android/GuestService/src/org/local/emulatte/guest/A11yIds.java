package org.local.emulatte.guest;

import java.util.Collection;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/**
 * Numbers nodes for one session. A number is never reused, so an old one is stale and cannot reach
 * another view. Has no Android types.
 */
final class A11yIds {
    /**
     * Web pages and long lists keep adding views, and a session can last for days. Past this size
     * only nodes that some watch still shows keep their numbers. An entry is about 100 bytes.
     */
    static final int MAX_KEPT = 100_000;

    /** About 64 KiB of keys per host window. Embedded views share the host's budget. */
    static final int MAX_SECRETS = 1_024;

    private final int mMaxKept;
    private final Map<A11yNode.Key, Integer> mIds = new HashMap<>();
    private final Map<Integer, Set<A11yNode.Key>> mShown = new HashMap<>();

    // Only keys survive a reconnect. All sessions synchronize on the same store.
    private static final Secrets SECRET_FIELDS = new Secrets();
    private final Secrets mSecret;

    private static final class Secrets {
        private static final class Window {
            final Set<A11yNode.Key> keys = new HashSet<>();
            boolean overflow;
        }

        private final Map<Integer, Window> mWindows = new HashMap<>();

        synchronized boolean add(A11yNode.Key key) {
            Window window = mWindows.computeIfAbsent(key.window(), unused -> new Window());
            if (window.overflow || window.keys.contains(key)) {
                return false;
            }
            if (window.keys.size() == MAX_SECRETS) {
                window.overflow = true;
                return true;
            }
            window.keys.add(key);
            return false;
        }

        synchronized boolean contains(A11yNode node) {
            Window window = mWindows.get(node.key.window());
            // A reveal can turn a formerly editable field into an ordinary label.
            return window != null && (window.keys.contains(node.key)
                    || (window.overflow && A11yRole.isField(A11yRole.of(node))));
        }
    }

    private int mLast;

    static A11yIds forSession() {
        return new A11yIds(MAX_KEPT, SECRET_FIELDS);
    }

    A11yIds() {
        this(MAX_KEPT);
    }

    A11yIds(int maxKept) {
        this(maxKept, new Secrets());
    }

    private A11yIds(int maxKept, Secrets secret) {
        mMaxKept = maxKept;
        mSecret = secret;
    }

    synchronized int of(A11yNode.Key key) {
        return mIds.computeIfAbsent(key, unused -> ++mLast);
    }

    /**
     * The node and the keyboard can both lose their password signals after a reveal. Remember
     * the key for the life of the guest process.
     */
    boolean isSecret(A11yNode node) {
        if (node.hasPasswordSignal()) {
            mSecret.add(node.key);
        }
        return mSecret.contains(node);
    }

    /** True when this mark changes the policy for the rest of the window. */
    boolean markSecret(A11yNode.Key key) {
        return mSecret.add(key);
    }

    /** Records what a display shows now, and forgets old views once there are too many. */
    synchronized void shown(int display, Collection<A11yNode.Key> keys) {
        mShown.put(display, new HashSet<>(keys));
        if (mIds.size() > mMaxKept) {
            Set<A11yNode.Key> kept = new HashSet<>();
            mShown.values().forEach(kept::addAll);
            mIds.keySet().retainAll(kept);
        }
    }
}
