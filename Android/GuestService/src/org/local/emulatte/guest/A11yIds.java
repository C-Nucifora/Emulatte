package org.local.emulatte.guest;

import java.util.Collection;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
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

    /** About 512 KiB of keys per host window. Embedded views share the host's budget. */
    static final int MAX_SECRETS = 8_192;
    static final int MAX_TOTAL_SECRETS = 65_536;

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

        private final Map<Integer, Window> mWindows = new LinkedHashMap<>();
        private int mCount;
        private final A11yHistory mHistory = new A11yHistory();

        synchronized void removed(int id) {
            Window window = mWindows.remove(id);
            if (window != null) {
                mCount -= window.keys.size();
                window.keys.forEach(mHistory::add);
                if (window.overflow) {
                    mHistory.add(new A11yNode.Key(id, A11yNode.WINDOW));
                }
            }
        }

        synchronized int windowCount() {
            return mWindows.size();
        }

        synchronized boolean add(A11yNode.Key key) {
            if (mHistory.contains(key)) {
                return false;
            }
            Window window = mWindows.get(key.window());
            if ((window != null && window.overflow)
                    || mHistory.contains(new A11yNode.Key(key.window(), A11yNode.WINDOW))) {
                mHistory.add(key);
                return false;
            }
            if (window == null) {
                window = new Window();
                mWindows.put(key.window(), window);
            } else if (window.keys.contains(key)) {
                return false;
            }
            if (window.keys.size() == MAX_SECRETS) {
                window.overflow = true;
                mHistory.add(key);
                return true;
            }
            window.keys.add(key);
            if (++mCount <= MAX_TOTAL_SECRETS) {
                return false;
            }
            // Insertion order is the age of the window's first retained mark.
            int oldest = mWindows.keySet().iterator().next();
            mWindows.get(oldest).overflow = true;
            removed(oldest);
            return true;
        }

        synchronized boolean contains(A11yNode node) {
            Window window = mWindows.get(node.key.window());
            // A reveal can turn a formerly editable field into an ordinary label.
            if (node.isWindow()) {
                return false;
            }
            if ((window != null && window.keys.contains(node.key)) || mHistory.contains(node.key)) {
                return true;
            }
            return A11yRole.isField(A11yRole.of(node)) && ((window != null && window.overflow)
                    || mHistory.contains(new A11yNode.Key(node.key.window(), A11yNode.WINDOW)));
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

    void removed(int window) {
        mSecret.removed(window);
    }

    int markedWindows() {
        return mSecret.windowCount();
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
