package org.local.emulatte.guest;

import java.text.BreakIterator;
import java.util.ArrayDeque;
import java.util.Collection;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.LongSupplier;
import java.util.function.Predicate;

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

    record Review(String key, Post pending) {}

    private record Sent(String id, String packageName, long time) {}

    record Target(String key, String packageName, long time) {}

    static String token(Object value) throws RequestException {
        try {
            if (value instanceof String id && UUID.fromString(id).toString().equals(id)) {
                return id;
            }
        } catch (IllegalArgumentException ignored) {
            // A UUID parser can include the input in its message.
        }
        throw new RequestException("Invalid notification id.", "refused");
    }

    /** Only committed posts have tokens. Removal, lock and disconnect clear the same map. */
    synchronized Target find(String id) {
        for (Map.Entry<String, Sent> entry : mSent.entrySet()) {
            Sent sent = entry.getValue();
            if (sent.id().equals(id)) {
                return new Target(entry.getKey(), sent.packageName(), sent.time());
            }
        }
        return null;
    }

    /**
     * Cancelling a summary takes its group too. The summary may have moved, or Android may
     * already list a replacement under a child's old key before the watch sends it.
     */
    synchronized boolean mayCancel(Target target, Collection<Target> posts) {
        if (!posts.contains(target)) {
            return false;
        }
        for (Target post : posts) {
            Sent sent = mSent.get(post.key());
            if (sent == null || sent.time() != post.time()
                    || !sent.packageName().equals(post.packageName())
                    || mPending.containsKey(post.key())) {
                return false;
            }
        }
        return true;
    }

    /** What one app may still send at once. Refills over time. */
    private static final class Allowance {
        private double mAlerts = GuestLimits.ALERT_BURST;
        private long mUpdated;

        Allowance(long now) {
            mUpdated = now;
        }

        /** Returns zero if the app may send now, or the milliseconds until it may. */
        long delay(long now) {
            mAlerts = Math.min(GuestLimits.ALERT_BURST, mAlerts
                    + (now - mUpdated) / (double) GuestLimits.ALERT_INTERVAL_MILLIS);
            mUpdated = now;
            return mAlerts >= 1 ? 0
                    : (long) Math.ceil((1 - mAlerts) * GuestLimits.ALERT_INTERVAL_MILLIS);
        }

        void use() {
            mAlerts--;
        }
    }

    private static final AtomicLong sStartOrder = new AtomicLong();
    private final LongSupplier mClock;
    private final Map<String, Allowance> mAllowances = new HashMap<>();
    private long mStartOrder;
    private long mSince = Long.MAX_VALUE;
    private final Map<String, Post> mPending = new LinkedHashMap<>();
    private final Map<String, Sent> mSent = new HashMap<>();
    private final ArrayDeque<String> mRemoved = new ArrayDeque<>();
    private boolean mRankingChanged;
    private volatile boolean mDisconnected;

    NotificationMirror() {
        this(() -> System.nanoTime() / 1_000_000);
    }

    NotificationMirror(LongSupplier clockMillis) {
        mClock = clockMillis;
    }

    /**
     * Removes characters that can reorder or hide text, then cuts it to limit UTF-16 units without
     * splitting a character. Line breaks become spaces unless lines is set.
     */
    static String clean(String text, int limit, boolean lines) {
        StringBuilder result = new StringBuilder();
        // Hidden characters could fill any limit, so stop at what is kept.
        for (int i = 0; i < text.length() && result.length() <= limit; ) {
            int c = text.codePointAt(i);
            i += Character.charCount(c);
            if (c == '\r' && i < text.length() && text.charAt(i) == '\n') {
                continue;
            }
            switch (Character.getType(c)) {
                case Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR ->
                        result.append(lines ? '\n' : ' ');
                case Character.CONTROL -> {
                    if (c == '\n' || c == '\r') {
                        result.append(lines ? '\n' : ' ');
                    } else if (c == '\t') {
                        result.append(' ');
                    }
                }
                case Character.FORMAT -> {
                    // The two joiners are part of ordinary spelling and emoji.
                    if (c == 0x200C || c == 0x200D) {
                        result.appendCodePoint(c);
                    }
                }
                // Apple's logo is a private-use character.
                case Character.PRIVATE_USE, Character.SURROGATE -> { }
                default -> result.appendCodePoint(c);
            }
        }
        if (result.length() <= limit) {
            return result.toString();
        }
        BreakIterator characters = BreakIterator.getCharacterInstance();
        characters.setText(result.toString());
        int end = characters.isBoundary(limit) ? limit : Math.max(characters.preceding(limit), 0);
        return result.substring(0, end);
    }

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

    static long beforeLockCheck() {
        return sStartOrder.get();
    }

    /** A slow lock query must not clear a watch started or unlocked while it ran. */
    synchronized void pause(long check) {
        if (mSince != Long.MAX_VALUE && mStartOrder <= check) {
            reset(false);
        }
    }

    /** A watch disconnected during its first lock check must never announce ready. */
    synchronized boolean reset(boolean accepting) {
        if (mDisconnected) {
            return false;
        }
        if (accepting) {
            mStartOrder = sStartOrder.incrementAndGet();
        }
        mSince = accepting ? System.currentTimeMillis() : Long.MAX_VALUE;
        mRankingChanged = false;
        mPending.clear();
        for (Sent sent : mSent.values()) {
            mRemoved.add(sent.id());
        }
        mSent.clear();
        notifyAll();
        return true;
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
        if (post != null && !hasRoom(key, post.packageName())) {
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

    /** An update to a known alert always fits. */
    private boolean hasRoom(String key, String packageName) {
        if (mSent.containsKey(key) || mPending.containsKey(key)) {
            return true;
        }
        int total = mSent.size();
        int own = 0;
        for (Sent sent : mSent.values()) {
            if (sent.packageName().equals(packageName)) {
                own++;
            }
        }
        for (Map.Entry<String, Post> pending : mPending.entrySet()) {
            if (!mSent.containsKey(pending.getKey())) {
                total++;
                if (pending.getValue().packageName().equals(packageName)) {
                    own++;
                }
            }
        }
        return total < GuestLimits.ALERTS && own < GuestLimits.ALERTS_PER_APP;
    }

    private void retract(String key) {
        Sent sent = mSent.remove(key);
        if (sent != null) {
            mRemoved.add(sent.id());
        }
    }

    synchronized void retract(Review review) {
        // A new public post may have arrived while Android's ranking was being checked.
        if (mPending.get(review.key()) == review.pending()) {
            mPending.remove(review.key());
        }
        retract(review.key());
    }

    private Set<String> keys() {
        var keys = new HashSet<>(mSent.keySet());
        keys.addAll(mPending.keySet());
        return keys;
    }

    synchronized void rankingChanged(Predicate<String> visible) {
        if (mSent.isEmpty() && mPending.isEmpty()) {
            return;
        }
        // Android can restore visibility before the watch reads the latest ranking.
        for (String key : keys()) {
            if (!visible.test(key)) {
                update(key, null);
            }
        }
        mRankingChanged = !mSent.isEmpty() || !mPending.isEmpty();
        notifyAll();
    }

    /** Recheck queued posts too, so restoring visibility cannot replay a hidden update. */
    synchronized Review[] refresh() {
        if (mSince == Long.MAX_VALUE) {
            reset(true);
        }
        if (!mRankingChanged) {
            return new Review[0];
        }
        mRankingChanged = false;
        return keys().stream().map(key -> new Review(key, mPending.get(key))).toArray(Review[]::new);
    }

    /** Waits once if idle, then returns null so the caller can recheck access. */
    synchronized Next next(long idleMillis) throws InterruptedException {
        // Drain removals before new posts. Only previously sent IDs can enter this queue.
        if (!mRemoved.isEmpty()) {
            return new Next(null, null, mRemoved.remove());
        }
        long wait = idleMillis;
        for (Map.Entry<String, Post> pending : mPending.entrySet()) {
            // A post that has to wait stays here, where a newer version or a removal replaces it.
            long delay = allowance(pending.getValue().packageName()).delay(mClock.getAsLong());
            if (delay == 0) {
                Sent sent = mSent.get(pending.getKey());
                return new Next(
                        pending.getKey(), pending.getValue(), sent == null ? null : sent.id());
            }
            wait = Math.min(wait, delay);
        }
        if (!mDisconnected && !mRankingChanged) {
            wait(wait);
        }
        return null;
    }

    private Allowance allowance(String packageName) {
        return mAllowances.computeIfAbsent(
                packageName, name -> new Allowance(mClock.getAsLong()));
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
        mSent.put(key, new Sent(id, post.packageName(), post.time()));
        allowance(post.packageName()).use();
        return true;
    }
}
