package org.local.emulatte.guest;

import java.util.ArrayDeque;
import java.util.concurrent.TimeUnit;
import java.util.function.BooleanSupplier;

/**
 * All watches, including any still returning from an earlier connection. Never hold the monitor
 * over an Android call or socket write. A wait owns no bytes beyond its last published screen.
 */
final class A11yBudget {
    static final A11yBudget SHARED = new A11yBudget(Runtime.getRuntime().maxMemory());
    // Allow for building the tree, its 1 MiB of text in UTF-16 and the encoder's working buffers.
    private static final long WORK = 4L << 20;
    static final long READ = WORK + (8L << 10) * A11yTree.MAX_NODES;

    private final long mLimit;
    private final ArrayDeque<Read> mWaiting = new ArrayDeque<>();
    private final ArrayDeque<Read> mActive = new ArrayDeque<>();
    private long mOrder;
    private long mUsed;
    private long mKept;

    A11yBudget(long heap) {
        mLimit = heap / 2;
    }

    synchronized long available() {
        return mLimit - mUsed;
    }

    synchronized boolean canGrow(long bytes) {
        return bytes <= mLimit - READ - mKept;
    }

    /** One Android cache per connection. A clear affects every walk on the connection. */
    final class Cache {
        private long mBytes;
        private int mWalking;
        private boolean mClosed;
        private boolean mReclaiming;
        private long mEpoch;

        void clear(BooleanSupplier clear) {
            clear(clear, null);
        }

        /**
         * Serialize the local clear with measuring a returned view and handing off its charge.
         * No budget lock is held over the clear. No cache lock is held while asking an app.
         */
        private synchronized void clear(BooleanSupplier clear, A11ySchedule schedule) {
            synchronized (A11yBudget.this) {
                if (mClosed) {
                    return;
                }
            }
            // Edits confirmed while another display held the cache share this read.
            if (schedule != null) {
                schedule.clearingCache();
            }
            // Do not change either the epoch or the debt on false, an exception or an Error.
            if (!clear.getAsBoolean()) {
                throw new IllegalStateException("Accessibility cache unavailable");
            }
            synchronized (A11yBudget.this) {
                mEpoch++;
                release(mBytes);
                mBytes = 0;
            }
        }

        void disconnect() {
            synchronized (A11yBudget.this) {
                mClosed = true;
                release(mBytes);
                mBytes = 0;
            }
        }
    }

    private synchronized void release(long bytes) {
        mUsed -= bytes;
        notifyAll();
    }

    /** One reservation from the first Android call until the last write, including failures. */
    final class Read implements AutoCloseable {
        private long mPlace;
        private long mAdmitted;
        private long mLastHandoff;
        private long mHandoffs;
        private long mDrainChecks;
        private long mDisplacedAt;
        private long mPassedBy;
        private long mDemand;
        private Cache mWaitingCache;
        private A11ySchedule mWaitingSchedule;
        private final boolean mActionOnly;
        private BooleanSupplier mAction;
        private boolean mProtected;
        private long mReserved;
        private long mSpent = WORK;
        private long mViews;
        private boolean mRetry;
        private boolean mFullReservation;
        private boolean mCancelled;
        private Cache mOwner;
        private BooleanSupplier mClear;
        private long mEpoch;
        private long mCache;
        private boolean mAdmittedAction;
        private boolean mReread;
        private boolean mFresh;
        private long mRetained;
        private long mPrevious;
        private long mGrowth;
        // A minimal truncated reply fits in the workspace even after a large view used the rest.
        private long mFrame = 1024;

        Read() {
            this(false);
        }

        /** Without the action, the watch would not have queued this read yet. */
        Read(boolean actionOnly) {
            mActionOnly = actionOnly;
        }

        boolean enter(long waitMillis) throws InterruptedException {
            return enter(waitMillis, null, null, () -> false, READ);
        }

        /** Remove even a waiter checking consent outside the budget lock. */
        void cancel() {
            synchronized (A11yBudget.this) {
                if (!mCancelled) {
                    mCancelled = true;
                    leaveQueue();
                    // Keep an admitted borrower visible to older waiters until close().
                    // It still holds the graph, but needs no more prefetch.
                    if (mOwner != null) {
                        mOwner.mWalking--;
                    }
                    A11yBudget.this.notifyAll();
                }
            }
        }

        boolean cancelled() {
            synchronized (A11yBudget.this) {
                return mCancelled;
            }
        }

        private long need() {
            // Published targets can grow or shrink while a read is waiting.
            return Math.min(mDemand, mLimit - mKept);
        }

        /** Can this waiter start now, or once the current borrowers finish? */
        private boolean fits(boolean includeBorrowers) {
            Cache cache = mWaitingCache;
            if (cache != null && cache.mReclaiming) {
                return false;
            }
            long free = available();
            int walking = cache == null ? 0 : cache.mWalking;
            if (includeBorrowers) {
                for (Read active : mActive) {
                    // A read queued before a handoff may have started after it.
                    if (active.mPlace > mPlace && active.mAdmitted > mLastHandoff) {
                        // Growth already counts against the capacity in need().
                        free += active.mReserved - active.mGrowth;
                        if (cache != null && active.mOwner == cache && !active.mCancelled) {
                            walking--;
                        }
                    }
                }
            }
            return free >= need() || (cache != null && walking == 0
                    && free + cache.mBytes >= need());
        }

        private void leaveQueue() {
            mWaiting.remove(this);
            mWaitingSchedule = null;
            mAction = null;
        }

        /** Only a queued read that has not claimed an action can move forward. */
        boolean canPromote() {
            synchronized (A11yBudget.this) {
                return mWaitingSchedule != null && !claimed();
            }
        }

        private boolean claimed() {
            if (mAction != null && !mAction.getAsBoolean()) {
                // A cache clear or a lost reservation can outlast the editor.
                mAction = null;
                A11yBudget.this.notifyAll();
            }
            return mAction != null;
        }

        private boolean interactive() {
            return claimed() || (mWaitingSchedule != null && mWaitingSchedule.actionPending());
        }

        private boolean expired() {
            return mActionOnly && !interactive();
        }

        /** Did just the action that passed us cause our first handoff? */
        private boolean onlyPromotion() {
            if (mPassedBy == 0 || mHandoffs != 0) {
                return false;
            }
            boolean compatible = false;
            for (Read active : mActive) {
                // An unchanged reply can release its last temporary byte before close().
                long borrowed = active.mReserved - active.mGrowth;
                if (active.mPlace <= mPlace || borrowed == 0) {
                    continue;
                }
                if (active.mPlace != mPassedBy) {
                    return false;
                }
                // Either reservation or the retained targets can change after promotion.
                // Growth is already in mKept, so count only the rest of this reservation.
                compatible = need() <= mLimit - mKept - borrowed;
            }
            return compatible;
        }

        /**
         * Stop replacing borrowers as soon as their return would let us start. A borrower
         * can itself stall in Android or a write. Only this waiter can let others pass
         * again, and only while reads already admitted at that handoff still block it.
         *
         * Give each successive group one more check to drain. If groups eventually
         * finish within a bounded number of our checks, one will finish before we yield
         * again, even with a replacement waiting at every release.
         */
        private void drain() {
            mProtected = mProtected || !onlyPromotion();
            // The click's own admission wakes us. Do not mistake it for a stall.
            if (mDisplacedAt != 0) {
                return;
            }
            if (++mDrainChecks > mHandoffs) {
                mDrainChecks = 0;
                mHandoffs++;
                mLastHandoff = mOrder;
                A11yBudget.this.notifyAll();
            }
        }

        /** Return the ordinary winner if this read can start, otherwise null. */
        private Read turn() {
            Read first = null;
            for (var queue = mWaiting.iterator(); queue.hasNext();) {
                Read waiting = queue.next();
                // The editor can disconnect while its watch checks the socket. Do not
                // hold back younger reads to make space for a walk that will never run.
                if (waiting.expired()) {
                    queue.remove();
                    waiting.mWaitingSchedule = null;
                    waiting.mCancelled = true;
                    A11yBudget.this.notifyAll();
                    continue;
                }
                if (!waiting.fits(false)) {
                    if (waiting.fits(true)) {
                        if (first == null && waiting == this) {
                            drain();
                        }
                        break;
                    }
                    if (waiting == this) {
                        return null;
                    }
                    continue;
                }
                if (first == null) {
                    first = waiting;
                    if (first != this && !interactive()) {
                        return null;
                    }
                }
                if (waiting.interactive()) {
                    return waiting == this ? first : null;
                }
                // Protection stops younger actions from passing this reader.
                if (waiting.mProtected) {
                    break;
                }
            }
            return first == this ? first : null;
        }

        /** Give the click one normal wait to finish. A notification cannot restart that wait. */
        private long remainingNanos(long waitMillis) {
            long interval = TimeUnit.MILLISECONDS.toNanos(waitMillis);
            if (mDisplacedAt != 0 && waitMillis > 0) {
                long left = interval - (System.nanoTime() - mDisplacedAt);
                if (left > 0) {
                    return left;
                }
                mDisplacedAt = 0;
            }
            return interval;
        }

        /** Check the queue, free space and reclaimable cache together before sleeping. */
        boolean enter(long waitMillis, Cache cache, BooleanSupplier clear, BooleanSupplier reread,
                long last) throws InterruptedException {
            return enter(waitMillis, cache, clear, reread, last, null);
        }

        boolean enter(long waitMillis, Cache cache, BooleanSupplier clear, BooleanSupplier reread,
                long last, A11ySchedule schedule) throws InterruptedException {
            while (true) {
                synchronized (A11yBudget.this) {
                    if (mCancelled) {
                        return false;
                    }
                    if (mPlace == 0) {
                        mPlace = ++mOrder;
                        mWaitingSchedule = schedule;
                        mWaiting.addLast(this);
                    }
                    mDemand = Math.max(READ, last);
                    mWaitingCache = cache;
                    long nanos = remainingNanos(waitMillis);
                    Read first = turn();
                    if (first == null) {
                        // An earlier reader can stop the scan before it reaches us.
                        if (expired()) {
                            cancel();
                            return false;
                        }
                        // A borrower can win the race after a clear. Android may refill the
                        // cache during the wait, so a fresh read must clear again on admission.
                        mFresh = false;
                        if (nanos > 0) {
                            TimeUnit.NANOSECONDS.timedWait(A11yBudget.this, nanos);
                        } else {
                            // For a nonblocking caller, one poll is one check.
                            mDisplacedAt = 0;
                        }
                        return false;
                    }
                    // Keep the schedule visible to turn() through the clear. Only claim a
                    // new action before a clear, even if a settled reread lost its reservation.
                    if ((!mFresh || mActionOnly) && !claimed()) {
                        // A click that replaces an expired edit needs its own clear.
                        mFresh = false;
                        mAction = mWaitingSchedule == null ? null : mWaitingSchedule.takeAction();
                        if ((first != this || mActionOnly) && mAction == null) {
                            // The editor changed between choosing this turn and claiming it.
                            A11yBudget.this.notifyAll();
                            continue;
                        }
                        // A click from a replaced watch requires fresh data but cannot
                        // keep an early turn alive after the editor disconnects.
                        mReread |= reread.getAsBoolean() || mAction != null;
                    }
                    long need = need();
                    if (available() >= need && (!mReread || mFresh)) {
                        // A failed clear, cancellation or lost reservation costs nobody a turn.
                        if (first != this) {
                            if (!interactive()) {
                                A11yBudget.this.notifyAll();
                                continue;
                            }
                            if (mAction == null) {
                                // Only a later action gives us priority. Claim it and clear
                                // again before spending its turn ahead of the older reader.
                                mFresh = false;
                                continue;
                            }
                            // The action took only the first reader's turn. Keep normal
                            // drain protection for readers that could not start or could
                            // never share the budget with this reservation.
                            for (Read waiting : mWaiting) {
                                if (waiting == this) {
                                    break;
                                }
                                if (waiting.mPlace > first.mPlace && waiting.fits(false)
                                        && waiting.need() <= mLimit - mKept - need) {
                                    waiting.mPassedBy = mPlace;
                                }
                            }
                            // A prior yield to a compatible edit must not extend the click's
                            // grace period. The first check after that interval can yield.
                            first.mDrainChecks = first.mHandoffs;
                            first.mProtected = true;
                            first.mDisplacedAt = System.nanoTime();
                        }
                        // turn() rechecked the claim after any cache clear.
                        mAdmittedAction = mAction != null;
                        leaveQueue();
                        mAdmitted = ++mOrder;
                        mActive.addLast(this);
                        mWaitingCache = null;
                        mFullReservation = need == mLimit - mKept;
                        mUsed += need;
                        mReserved = need;
                        mOwner = cache;
                        mClear = clear;
                        if (cache != null) {
                            cache.mWalking++;
                            mEpoch = cache.mEpoch;
                        }
                        A11yBudget.this.notifyAll();
                        return true;
                    }
                }
                // Keep our place in line. Recheck after the clear in case another read grew.
                cache.clear(clear, schedule);
                mFresh = true;
            }
        }

        boolean admittedAction() {
            return mAdmittedAction;
        }

        /** A pressure clear alone does not count as an editor confirmation. */
        boolean reread() {
            return mReread;
        }

        boolean fresh() {
            return mFresh;
        }

        long required() {
            // Predict a whole walk even if a concurrent clear freed some earlier copies.
            return Math.max(READ, WORK + mViews + mFrame - 1024);
        }

        boolean retry() {
            return mRetry;
        }

        /** A large parcel can exceed the estimate. Never wait for more while holding a tree. */
        private boolean spend(long bytes, boolean frame) {
            long extra = mSpent + bytes - mReserved;
            if (extra > 0) {
                synchronized (A11yBudget.this) {
                    if (extra > available()) {
                        // Never wait with the partial tree. A peer's temporary charge may be
                        // all that prevented this view or frame from fitting on its own.
                        long capacity = mLimit - mKept;
                        long copies = mOwner == null ? 0 : mOwner.mBytes;
                        if (!mFullReservation && mReserved + available() + copies < capacity
                                && mSpent + bytes - (frame ? mCache : 0) <= capacity) {
                            mRetry = true;
                        }
                        return false;
                    }
                    mReserved += extra;
                    mUsed += extra;
                }
            }
            mSpent += bytes;
            return true;
        }

        /** The reader still owns its graph. Only Android's copies from the old epoch are gone. */
        private void accountClear() {
            if (mEpoch != mOwner.mEpoch) {
                mSpent -= mCache;
                mCache = 0;
                mEpoch = mOwner.mEpoch;
            }
        }

        /** Reuse the space for Android's copies while we still hold the views themselves. */
        void clearForReply() {
            synchronized (mOwner) {
                accountClear();
                reclaim(true);
            }
        }

        /** Do not evict another walk's prefetch. Mid-walk, reclaim only older visits.
         * Called with the cache lock held. Keep new walks out until the clear finishes. */
        private boolean reclaim(boolean includeOwn) {
            synchronized (A11yBudget.this) {
                if (mCancelled || mOwner.mWalking != 1
                        || (mOwner.mBytes == 0 && (!includeOwn || mCache == 0))) {
                    return false;
                }
                mOwner.mReclaiming = true;
            }
            try {
                mOwner.clear(mClear);
                accountClear();
                // Recheck contention against the space left after the actual clear.
                mRetry = false;
                return true;
            } finally {
                synchronized (A11yBudget.this) {
                    mOwner.mReclaiming = false;
                    A11yBudget.this.notifyAll();
                }
            }
        }

        /** Account for the framework copy, the reader's copy, collections and variable data. */
        boolean view(int parcelBytes) {
            synchronized (mOwner) {
                accountClear();
                long bytes = 4096L + 4L * parcelBytes;
                long cached = 1024L + 2L * parcelBytes;
                if (!spend(bytes, false)) {
                    if (!reclaim(false)) {
                        return false;
                    }
                    // Android returned this view before the clear. Only our copy survives it.
                    if (!spend(bytes - cached, false)) {
                        return false;
                    }
                } else {
                    mCache += cached;
                }
                mViews += bytes;
                return true;
            }
        }

        /** Transfer only views measured since the last successful clear. */
        void cached() {
            if (mOwner == null) {
                return;
            }
            synchronized (mOwner) {
                accountClear();
                synchronized (A11yBudget.this) {
                    if (!mCancelled) {
                        mOwner.mWalking--;
                        A11yBudget.this.notifyAll();
                    }
                    if (!mOwner.mClosed) {
                        mOwner.mBytes += mCache;
                        mReserved -= mCache;
                        mSpent -= mCache;
                    }
                    mCache = 0;
                    mOwner = null;
                }
            }
        }

        /** The walk has finished. Even its own cached copies can give the reply more room. */
        private boolean makeRoomForFrame(long extra) {
            if (mOwner == null || mSpent + extra <= mReserved) {
                return spend(extra, true);
            }
            synchronized (mOwner) {
                accountClear();
                if (spend(extra, true)) {
                    return true;
                }
                return reclaim(true) && spend(extra, true);
            }
        }

        /** Reserve the outgoing bytes before allocating them. */
        boolean frame(int bytes) {
            // A trimmed second pass reuses the first pass's reservation.
            long needed = bytes + 64L * (1 + bytes / A11yJson.CHUNK_CHARS);
            long extra = needed - mFrame;
            if (extra > 0 && !makeRoomForFrame(extra)) {
                return false;
            }
            mFrame = Math.max(mFrame, needed);
            return true;
        }

        /** Both sets count in mUsed through delivery. Only growth needs long-term space. */
        boolean retain(long bytes, long previous) {
            synchronized (A11yBudget.this) {
                long growth = Math.max(0, bytes - previous);
                if (!canGrow(growth) || bytes + mFrame + mCache > mReserved) {
                    return false;
                }
                mKept += growth;
                mGrowth = growth;
                mPrevious = previous;
                mRetained = bytes;
                return true;
            }
        }

        /** The call that held the graph has returned. Keep only the reply and the new targets. */
        void sending(boolean changed) {
            synchronized (A11yBudget.this) {
                long bytes = changed ? mFrame : 0;
                release(mReserved - bytes - mRetained);
                mReserved = bytes + mRetained;
            }
        }

        /** Transfer the new targets to the watch. A failed send releases them in close(). */
        long publish() {
            synchronized (A11yBudget.this) {
                long bytes = mRetained;
                mReserved -= bytes;
                mKept -= mPrevious + mGrowth - bytes;
                release(mPrevious);
                mPrevious = mGrowth = mRetained = 0;
                return bytes;
            }
        }

        @Override public void close() {
            cached();
            synchronized (A11yBudget.this) {
                leaveQueue();
                mActive.remove(this);
                mKept -= mGrowth;
                release(mReserved);
                mReserved = mRetained = mGrowth = mPrevious = 0;
            }
        }
    }

    synchronized void forget(long bytes) {
        mKept -= bytes;
        release(bytes);
    }
}
