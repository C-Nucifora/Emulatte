package org.local.emulatte.guest;

import java.util.Collection;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.concurrent.atomic.AtomicInteger;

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

    /** Limit exact marks per host window. Embedded views share the host's budget. */
    static final int MAX_SECRETS = 8_192;
    static final int MAX_TOTAL_SECRETS = 65_536;

    private final int mMaxKept;
    // A view can disappear for a frame and come back as a different control.
    record Numbered(int id, int connection, boolean linked) {}

    private final Map<A11yNode.Key, Numbered> mIds = new HashMap<>();
    private final Map<Integer, Set<A11yNode.Key>> mShown = new HashMap<>();

    // Only numeric marks survive a reconnect. All sessions synchronize on the same store.
    private static final Secrets SECRET_FIELDS = new Secrets();
    private final Secrets mSecret;
    private final long mSession;

    private static final class Secrets {
        private record Size(int count, long window) {}

        private record Origin(long session, int window) {
            // The field must stay masked regardless of the window registration.
            static final Origin AMBIGUOUS = new Origin(-1, -1);
        }

        private static final class Window {
            final Map<A11yNode.Field, Origin> first = new HashMap<>();
            Set<A11yNode.Mark> additional = Set.of();

            int size() {
                return first.size() + additional.size();
            }

            boolean matches(A11yNode.Mark key, long session) {
                Origin origin = first.get(key.field());
                // Reconnecting gives even a still-visible password a new registration.
                return origin != null && (origin.session() != session
                        || origin.window() == key.window() || additional.contains(key));
            }

            void remember(A11yNode.Mark key, long session) {
                if (first.putIfAbsent(key.field(), new Origin(session, key.window())) != null) {
                    if (additional.isEmpty()) {
                        additional = new HashSet<>();
                    }
                    additional.add(key);
                }
            }
        }

        private long mLastSession;

        synchronized long newSession() {
            return ++mLastSession;
        }

        // A covered window can return with the same ID. Keep its marks, even after a removal
        // event. An empty window stands for a collapsed set and costs one record.
        private final Map<Long, Window> mWindows = new HashMap<>();
        // At most eight full sets fit. Keep their keys for views that turn into labels.
        private final Set<Long> mOverflow = new HashSet<>();
        // Only sets of at least two can free space. Avoid scanning thousands of windows on
        // every insertion when many windows have just one or two passwords.
        private final TreeSet<Size> mSizes = new TreeSet<>(
                Comparator.comparingInt(Size::count).thenComparingLong(Size::window));
        private int mCount;
        private boolean mMaskUnknown;

        synchronized int windowCount() {
            return mWindows.size();
        }

        synchronized boolean add(A11yNode.Mark key, long session) {
            long id = key.host();
            Window keys = mWindows.get(id);
            if (keys == null) {
                if (mWindows.size() == MAX_TOTAL_SECRETS) {
                    // Every record already belongs to a different window.
                    boolean changed = !mMaskUnknown;
                    mMaskUnknown = true;
                    return changed;
                }
                keys = new Window();
                mWindows.put(id, keys);
            } else if (keys.size() == 0) {
                return false;
            }
            // An old read can finish after a new session has marked the same numbers.
            // Its password could now have any registration, including an unmarked one.
            if (session < mLastSession) {
                Origin previous = keys.first.replace(key.field(), Origin.AMBIGUOUS);
                if (previous != null) {
                    return previous.session() == mLastSession;
                }
            }
            if (keys.matches(key, session)) {
                return false;
            }
            if (keys.size() == MAX_SECRETS) {
                // Preserve a saved password even if the new window turns it into a label.
                boolean widened = keys.first.replace(key.field(), Origin.AMBIGUOUS) != null;
                return mOverflow.add(id) || widened;
            }
            if (keys.size() >= 2) {
                mSizes.remove(new Size(keys.size(), id));
            }
            keys.remember(key, session);
            if (keys.size() >= 2) {
                mSizes.add(new Size(keys.size(), id));
            }
            if (++mCount <= MAX_TOTAL_SECRETS) {
                return false;
            }
            collapse(mSizes.pollLast().window());
            return true;
        }

        private void collapse(long id) {
            mOverflow.remove(id);
            mCount -= mWindows.put(id, new Window()).size() - 1;
        }

        synchronized boolean contains(A11yNode node, long session) {
            if (node.isWindow()) {
                return false;
            }
            long id = node.mark.host();
            Window keys = mWindows.get(id);
            if (keys != null && keys.matches(node.mark, session)) {
                return true;
            }
            boolean allFields = keys == null ? mMaskUnknown : keys.size() == 0 || mOverflow.contains(id);
            return allFields && A11yRole.isField(A11yRole.of(node));
        }
    }

    // Android can rebind the bridge without ending the Mac's grant. Late walks
    // from a previous grant still use their own counter.
    private static volatile AtomicInteger sNumbers = new AtomicInteger();
    private final AtomicInteger mLast;

    static void beginSession() {
        sNumbers = new AtomicInteger();
    }

    static A11yIds forSession() {
        return new A11yIds(MAX_KEPT, SECRET_FIELDS, sNumbers);
    }

    A11yIds() {
        this(MAX_KEPT);
    }

    A11yIds(int maxKept) {
        this(maxKept, new Secrets(), new AtomicInteger());
    }

    private A11yIds(int maxKept, Secrets secret, AtomicInteger numbers) {
        mMaxKept = maxKept;
        mSecret = secret;
        mSession = secret.newSession();
        mLast = numbers;
    }

    synchronized int of(A11yNode.Key key) {
        return mIds.computeIfAbsent(key, unused -> new Numbered(reserve(), -1, false)).id();
    }

    synchronized Numbered known(A11yNode.Key key) {
        return mIds.get(key);
    }

    /** Reserved numbers are never reused, even if the write fails. */
    int reserve() {
        return mLast.updateAndGet(Math::incrementExact);
    }

    /** Only commit the part of the tree actually delivered and accepted. */
    synchronized void publish(int display, Map<Integer, A11yActions.Target> targets) {
        Set<A11yNode.Key> keys = new HashSet<>();
        targets.forEach((id, target) -> {
            Numbered old = mIds.get(target.key());
            if (old == null || old.id() != id) {
                mIds.put(target.key(), new Numbered(id, target.connection(), target.paragraph() != null));
            }
            keys.add(target.key());
        });
        remember(display, keys);
    }

    /**
     * The node and the keyboard can both lose their password signals after a reveal. Remember
     * the key while the window still has an exact record.
     */
    boolean isSecret(A11yNode node) {
        if (node.hasPasswordSignal()) {
            mSecret.add(node.mark, mSession);
            return true;
        }
        return mSecret.contains(node, mSession);
    }

    /** True when a newly masked field might already have been encoded. */
    boolean markSecret(A11yNode.Mark key) {
        return mSecret.add(key, mSession);
    }

    int markedWindows() {
        return mSecret.windowCount();
    }

    /** A write blocked on an old connection must not keep all of that session's IDs. */
    synchronized void disconnect() {
        mShown.clear();
        mIds.clear();
    }

    /** Records what a display shows now, and forgets old views once there are too many. */
    synchronized void shown(int display, Collection<A11yNode.Key> keys) {
        remember(display, new HashSet<>(keys));
    }

    private void remember(int display, Set<A11yNode.Key> keys) {
        if (keys.isEmpty()) {
            mShown.remove(display);
        } else {
            mShown.put(display, keys);
        }
        if (mIds.size() > mMaxKept) {
            Set<A11yNode.Key> kept = new HashSet<>();
            mShown.values().forEach(kept::addAll);
            mIds.keySet().retainAll(kept);
        }
    }
}
