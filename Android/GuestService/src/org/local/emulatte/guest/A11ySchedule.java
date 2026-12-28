package org.local.emulatte.guest;

import java.util.function.BooleanSupplier;

/**
 * Decides when one watch reads the screen again. Times are in milliseconds from any steady clock.
 * Has no Android types.
 */
final class A11ySchedule {
    /**
     * The least time from the end of one snapshot to the start of the next. It folds a burst of
     * events into one read and keeps a display to ten reads a second. Unless responding to an
     * action, wait at least as long as the last read took, up to {@link #MAX_REST_MS}.
     */
    static final long INTERVAL_MS = 100;
    /**
     * A stalled app can make a read take almost five seconds. Without this a lock change
     * could then wait as long again.
     */
    static final long MAX_REST_MS = 1_000;
    /**
     * Android sends no event when an animation moves a view, so the bounds it cached can be wrong.
     * Once events have stopped for this long, the watch reads everything again without the cache.
     */
    static final long SETTLE_MS = 500;

    // EDIT waits for admission of an edit or focus request. Neither makes an ordinary read due.
    enum Work { NONE, READ, REREAD, EDIT }

    private static final long NEVER = Long.MAX_VALUE;

    private static final long MAX_RETRY_MS = 1_000;
    private long mFirstRejected = NEVER;
    private long mDue;
    private long mSettled = NEVER;
    private long mClick = NEVER;
    private boolean mAction;
    private BooleanSupplier mCommit;
    private BooleanSupplier mLaterCommit;
    private boolean mLaterCovered;
    private BooleanSupplier mFocus;
    private long mAfterClick = NEVER;
    private boolean mDeferredClick;
    private long mEarliest;
    private long mRested;
    private long mConfirm = NEVER;
    private A11yNode.Mark mCandidate;
    private A11yEditor.State mState;

    synchronized A11yRead begin(int display, long now) {
        return new A11yRead(display, mFirstRejected != NEVER && now - mFirstRejected >= MAX_RETRY_MS);
    }

    synchronized void rejected(long now) {
        if (mFirstRejected == NEVER) {
            mFirstRejected = now;
        }
        editorChanged(now);
    }

    synchronized void accepted(long now, boolean masked) {
        mFirstRejected = NEVER;
        if (masked) {
            request(now); // Restore ordinary fields as soon as the keyboard settles.
        }
    }

    synchronized void editorChanged(long now) {
        forgetEditor();
        changed(now);
    }

    synchronized void forgetEditor() {
        mCandidate = null;
        mConfirm = NEVER;
    }

    synchronized boolean confirm(A11yNode.Mark key, A11yEditor.State state, Work work,
            A11yIds ids, long now) {
        if (key == null) {
            forgetEditor();
        } else if (!key.equals(mCandidate) || state != mState) {
            mCandidate = key;
            mState = state;
            // Animation events can postpone the geometry reread forever.
            mConfirm = now + SETTLE_MS;
        } else if (work == Work.REREAD && now >= mConfirm) {
            mConfirm = NEVER;
            // Overflow changes the masking of fields we already encoded. Read them again.
            return !ids.markSecret(key);
        }
        return true;
    }

    A11ySchedule(long now) {
        mDue = now;
        mEarliest = mRested = now;
    }

    synchronized void changed(long now) {
        long before = next();
        mDue = Math.min(mDue, now);
        mSettled = now + SETTLE_MS;
        // Apps can send hundreds of events a second. Wake the watch only if it has to start sooner.
        if (next() < before) {
            notifyAll();
        }
    }

    /** A click may change a label asynchronously without a matching accessibility event. */
    synchronized void clicked(long now) {
        clicked(now, true);
    }

    synchronized boolean clicked(long now, boolean ownAction) {
        boolean wakeQueue = ownAction && !mAction;
        mAction |= ownAction;
        mClick = Math.min(mClick, now);
        mAfterClick = now + SETTLE_MS;
        notifyAll();
        return wakeQueue;
    }

    /** Unlike a click, a confirmed edit needs no second read after the screen settles. */
    synchronized boolean committed(BooleanSupplier current) {
        boolean wakeQueue = !actionPending();
        mLaterCommit = null;
        mCommit = current;
        notifyAll();
        return wakeQueue;
    }

    /** A burst needs one fresh read after the usual rest, even in a silent app. */
    synchronized void laterCommit(BooleanSupplier current) {
        if (!commitPending()) {
            mLaterCommit = current;
            mLaterCovered = false;
            notifyAll();
        }
    }

    /** A clear can block or lose its reservation. Keep the request until admission. */
    synchronized void clearingCache() {
        mLaterCovered = mLaterCommit != null;
    }

    /** Android can have cached the old value before the clear even returns. */
    synchronized void startingFresh() {
        if (mLaterCovered) {
            mLaterCommit = null;
        }
    }

    private boolean laterPending() {
        if (mLaterCommit != null && !mLaterCommit.getAsBoolean()) {
            mLaterCommit = null;
        }
        return mLaterCommit != null;
    }

    /** Focus can precede the input connection. It never claims that connection's first edit. */
    synchronized boolean focused(BooleanSupplier current) {
        boolean wakeQueue = !actionPending();
        mFocus = current;
        notifyAll();
        return wakeQueue;
    }

    private boolean focusPending() {
        if (mFocus != null && !mFocus.getAsBoolean()) {
            mFocus = null;
        }
        return mFocus != null;
    }

    /** Only in-memory identity checks here. The budget can hold its lock while asking. */
    private boolean commitPending() {
        if (mCommit != null && !mCommit.getAsBoolean()) {
            mCommit = null;
        }
        return mCommit != null;
    }

    synchronized boolean actionPending() {
        if (focusPending()) {
            return true;
        }
        return mAction || commitPending();
    }

    /** One clear covers all actions claimed together. Each can expire independently
     * until the reader has actually reserved its space. */
    synchronized BooleanSupplier takeAction() {
        BooleanSupplier pending = mAction ? () -> true : commitPending() ? mCommit : null;
        mCommit = null;
        mAction = false;
        if (!focusPending()) {
            return pending;
        }
        BooleanSupplier focus = mFocus;
        mFocus = null;
        return pending == null ? focus : () -> pending.getAsBoolean() || focus.getAsBoolean();
    }

    /** A queued read can cover a click. Leave its settled read and other requests pending. */
    synchronized boolean takeClick() {
        boolean pending = mClick != NEVER;
        mClick = NEVER;
        return pending;
    }

    /** Asks for a snapshot without counting it as a change on the screen. */
    synchronized void request(long now) {
        mDue = Math.min(mDue, now);
        notifyAll();
    }

    /** Returns the work to start now, if any. The caller reports back with {@link #finished}. */
    synchronized Work take(long now) {
        return take(now, false);
    }

    synchronized Work take(long now, boolean retryFresh) {
        if (now < next()) {
            return Work.NONE;
        }
        if (now >= mRested && laterPending()) {
            mCommit = mLaterCommit;
            mLaterCommit = null;
        }
        // Losing the only edit or focus request must not create an ordinary request.
        Work work = mDue == NEVER ? Work.EDIT : Work.READ;
        mDue = NEVER;
        boolean reread = takeClick() || now >= mSettled || now >= mAfterClick || now >= mConfirm;
        if (now >= mSettled) {
            mSettled = NEVER;
        }
        if (now >= mAfterClick) {
            mAfterClick = NEVER;
            // A retry can outlast the settled read. Park it until delivery so it
            // cannot keep waking a screen whose action targets still do not fit.
            mDeferredClick = retryFresh;
        }
        return reread ? Work.REREAD : work;
    }

    synchronized void delivered(long now) {
        if (mDeferredClick) {
            mDeferredClick = false;
            if (mAfterClick == NEVER) {
                mAfterClick = now;
            }
        }
    }

    /**
     * {@code took} is how long the read lasted, in milliseconds, without the time to send it. A
     * read that failed or whose snapshot was not sent passes 0.
     */
    synchronized void finished(long now, long took) {
        mEarliest = now + INTERVAL_MS;
        mRested = Math.max(mEarliest, now + Math.min(MAX_REST_MS, took));
    }

    synchronized boolean resting(long now) {
        return now < mRested;
    }

    /** Waits until there is work, something changes or the idle time is over. */
    synchronized void await(long now, long idleMillis) throws InterruptedException {
        long delay = Math.min(idleMillis, next() - now);
        if (delay > 0) {
            wait(delay);
        }
    }

    /** Waits for a change or the idle time, whether or not there is work. */
    synchronized void pause(long idleMillis) throws InterruptedException {
        wait(idleMillis);
    }

    synchronized void wake() {
        notifyAll();
    }

    /** When the next work is due. Never sooner than the interval allows. */
    synchronized long next() {
        // Leave conditional actions for admission, so a change of editor can still cancel them.
        if (commitPending() || focusPending()) {
            return mEarliest;
        }
        long click = Math.max(mClick, mAction ? mEarliest : mRested);
        if (laterPending()) {
            return Math.min(click, mRested);
        }
        long reread = Math.min(mAfterClick, Math.min(mSettled, mConfirm));
        return Math.min(click, Math.max(mRested, Math.min(mDue, reread)));
    }
}
