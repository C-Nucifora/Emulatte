package org.local.emulatte.guest;

import java.util.Collection;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;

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
    // Only keys survive a reconnect. Never retain the nodes or their text.
    private static final Set<A11yNode.Key> SECRET_FIELDS = ConcurrentHashMap.newKeySet();
    private final Set<A11yNode.Key> mSecret;
    private int mLast;

    static A11yIds forSession() {
        return new A11yIds(MAX_KEPT, SECRET_FIELDS);
    }

    A11yIds() {
        this(MAX_KEPT);
    }

    A11yIds(int maxKept) {
        this(maxKept, new HashSet<>());
    }

    private A11yIds(int maxKept, Set<A11yNode.Key> secret) {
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
    synchronized boolean isSecret(A11yNode node) {
        if (node.isSecret()) {
            mSecret.add(node.key);
        }
        return mSecret.contains(node.key);
    }

    synchronized void markSecret(A11yNode node) {
        node.password = true;
        mSecret.add(node.key);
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
