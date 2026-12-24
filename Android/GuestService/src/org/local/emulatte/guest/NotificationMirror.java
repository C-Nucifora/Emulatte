package org.local.emulatte.guest;

import java.util.ArrayDeque;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;

/** Decides what one watch may mirror. Has no Android types, so the host tests can run it. */
final class NotificationMirror {
    // Values of the Android constants with the same names.
    static final int VISIBILITY_PUBLIC = 1;
    static final int VISIBILITY_NO_OVERRIDE = -1000;
    static final int FLAG_LOCAL_ONLY = 0x100;
    static final int IMPORTANCE_NONE = 0;

    record Post(long time, String packageName, String title, String text) {}

    /** A removal if post is null. Otherwise a post, with the ID of the version it replaces. */
    record Next(String key, Post post, String id) {}

    private long mSince = Long.MAX_VALUE;
    private final Map<String, Post> mPending = new LinkedHashMap<>();
    private final Map<String, String> mSent = new HashMap<>();
    private final ArrayDeque<String> mRemoved = new ArrayDeque<>();
    private boolean mRankingChanged;
    private volatile boolean mDisconnected;

    static boolean shareable(int visibility, int flags) {
        return visibility == VISIBILITY_PUBLIC && (flags & FLAG_LOCAL_ONLY) == 0;
    }

    static boolean visible(boolean suspended, boolean sensitive, int importance,
            int channelImportance, int channelVisibility, int visibilityOverride) {
        return !suspended && !sensitive
                && importance != IMPORTANCE_NONE && channelImportance != IMPORTANCE_NONE
                && allowsPublic(channelVisibility) && allowsPublic(visibilityOverride);
    }

    private static boolean allowsPublic(int visibility) {
        return visibility == VISIBILITY_PUBLIC || visibility == VISIBILITY_NO_OVERRIDE;
    }

    synchronized void reset(boolean accepting) {
        mSince = accepting ? System.currentTimeMillis() : Long.MAX_VALUE;
        mRankingChanged = false;
        mPending.clear();
        mRemoved.addAll(mSent.values());
        mSent.clear();
        notifyAll();
    }

    synchronized void disconnect() {
        mDisconnected = true;
        mPending.clear();
        mSent.clear();
        mRemoved.clear();
        notifyAll();
    }

    boolean disconnected() {
        return mDisconnected;
    }

    synchronized boolean accepts(long time) {
        return !mDisconnected && time >= mSince;
    }

    synchronized void update(String key, Post post) {
        if (mDisconnected) {
            return;
        }
        // Move a frequently updated key to the back so it cannot starve other posts.
        mPending.remove(key);
        if (post == null || !accepts(post.time())) {
            retract(key);
        } else {
            mPending.put(key, post);
        }
        notifyAll();
    }

    synchronized void retract(String key) {
        String id = mSent.remove(key);
        if (id != null) {
            mRemoved.add(id);
        }
    }

    synchronized void rankingChanged() {
        if (!mSent.isEmpty() || !mPending.isEmpty()) {
            mRankingChanged = true;
            notifyAll();
        }
    }

    /** Resumes after an unlock and returns the sent keys whose ranking needs another check. */
    synchronized String[] refresh() {
        if (mSince == Long.MAX_VALUE) {
            mSince = System.currentTimeMillis();
        }
        if (!mRankingChanged) {
            return new String[0];
        }
        mRankingChanged = false;
        return mSent.keySet().toArray(new String[0]);
    }

    /** Waits once if idle, then returns null so the caller can recheck access. */
    synchronized Next next(long idleMillis) throws InterruptedException {
        // Drain removals before new posts. Only previously sent IDs can enter this queue.
        if (!mRemoved.isEmpty()) {
            return new Next(null, null, mRemoved.remove());
        }
        if (!mPending.isEmpty()) {
            String key = mPending.keySet().iterator().next();
            return new Next(key, mPending.get(key), mSent.get(key));
        }
        if (!mDisconnected && !mRankingChanged) {
            wait(idleMillis);
        }
        return null;
    }

    /** Marks a post as sent, unless a removal, newer update or disconnect overtook it. */
    synchronized boolean commit(String key, Post post, String id, boolean allowed) {
        if (mDisconnected || mRankingChanged || mPending.get(key) != post) {
            return false;
        }
        if (!allowed) {
            update(key, null);
            return false;
        }
        mPending.remove(key);
        mSent.put(key, id);
        return true;
    }
}
