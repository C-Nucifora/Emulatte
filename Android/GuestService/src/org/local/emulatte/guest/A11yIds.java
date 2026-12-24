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

    private final int mMaxKept;
    private final Map<A11yNode.Key, Integer> mIds = new HashMap<>();
    private final Map<Integer, Set<A11yNode.Key>> mShown = new HashMap<>();
    private final Set<A11yNode.Key> mSecret = new HashSet<>();
    private int mLast;

    A11yIds() {
        this(MAX_KEPT);
    }

    A11yIds(int maxKept) {
        mMaxKept = maxKept;
    }

    synchronized int of(A11yNode.Key key) {
        return mIds.computeIfAbsent(key, unused -> ++mLast);
    }

    /**
     * Compose and web pages drop every sign of a password field when they reveal the password. So
     * a view that was one stays one until the session ends. Returns whether this is such a view.
     */
    synchronized boolean isSecret(A11yNode node) {
        if (node.isSecret()) {
            mSecret.add(node.key);
        }
        return mSecret.contains(node.key);
    }

    /** Records what a display shows now, and forgets old views once there are too many. */
    synchronized void shown(int display, Collection<A11yNode.Key> keys) {
        mShown.put(display, new HashSet<>(keys));
        if (mIds.size() > mMaxKept) {
            Set<A11yNode.Key> kept = new HashSet<>();
            mShown.values().forEach(kept::addAll);
            mIds.keySet().retainAll(kept);
            mSecret.retainAll(kept);
        }
    }
}
