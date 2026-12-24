package org.local.emulatte.guest;

import java.util.ArrayDeque;

/**
 * Decides when the next operation from the Mac may go to the editor, so that the app sees text
 * and raw keys in the order the Mac produced them.
 *
 * Text reaches the app through its InputConnection. A raw key reaches it through the engine's
 * keyboard, and Android shows every such key to the input method before the app's views get it.
 * So the input method is the one place that sees both. Each operation names the raw keys the Mac
 * sent before it. This class holds the operation back until those keys have passed, and until
 * the app has confirmed that it dealt with them.
 *
 * A confirm is one call to the editor that waits for its answer. The app runs such calls in the
 * order they were made, on the thread that also takes its keys. The service makes the call and
 * reports here. Keys are given as the engine's key code, negative for a release.
 *
 * Uses no Android classes. Use from one thread. Times are milliseconds from any steady clock.
 */
final class TextInputOrder {
    /**
     * How long an operation waits for a key that the Mac named and the input method has not
     * seen. Android does not show it every key: the system and the app may take one first.
     */
    static final long KEY_WAIT_MILLIS = 100;
    /** How long operations wait for the next editor after the app closed the connection. */
    static final long EDITOR_WAIT_MILLIS = 250;
    /**
     * Confirms that must start and finish after a key passed. The first lets the app hand the
     * key to its views. By the end of the third the app has also acted on a change of editor
     * that the key caused, and the answer shows whether the old connection still works.
     */
    static final int SETTLES = 3;
    /** Keys that passed and that no operation has named yet. Older ones are forgotten. */
    static final int MAX_SEEN = 64;
    /** Keys one operation can name. The Mac counts the older ones it leaves out. */
    static final int MAX_KEYS = 32;

    enum Step {
        /** The oldest waiting operation may go to the editor now. */
        APPLY,
        /** Start a confirm, then ask again. */
        CONFIRM,
        /** Nothing to do before the next event, or before {@link #wake}. */
        WAIT
    }

    static final long NEVER = Long.MAX_VALUE;

    private static final class Waiting {
        final int[] keys;
        final int skipped;
        final long deadline;
        boolean passed;
        /** The confirm that takes a last look for missing keys, or 0 if none is needed yet. */
        long look;

        Waiting(int[] keys, int skipped, long deadline) {
            this.keys = keys;
            this.skipped = skipped;
            this.deadline = deadline;
            this.passed = keys.length == 0;
        }
    }

    /** Keys that passed, oldest first, up to the last one an operation named. */
    private final ArrayDeque<Integer> mSeen = new ArrayDeque<>();
    private final ArrayDeque<Waiting> mWaiting = new ArrayDeque<>();
    /** For each operation that went to the editor, the confirm that shows the app ran it. */
    private final ArrayDeque<Long> mUnconfirmed = new ArrayDeque<>();
    /** Confirms started and finished. At most one is under way. */
    private long mStarted;
    private long mDone;
    /** The confirm that must finish before anything follows the keys that passed. */
    private long mSettleAt;
    /** Until then the editor's connection is closed and the next editor is awaited. */
    private long mStaleUntil;

    /**
     * An operation arrived. {@code keys} are the raw keys the Mac sent since its last operation,
     * oldest first. If there were too many to name, {@code skipped} counts the older ones.
     */
    void add(int[] keys, int skipped, long now) {
        mWaiting.addLast(new Waiting(keys, skipped, now + KEY_WAIT_MILLIS));
    }

    /** The input method saw a key and is about to answer the app. */
    void keySeen(int key) {
        if (mSeen.size() == MAX_SEEN) {
            mSeen.removeFirst();
        }
        mSeen.addLast(key);
        mSettleAt = Math.max(mSettleAt, mStarted + SETTLES);
    }

    /** What to do now. Call again after APPLY and CONFIRM, and after every event. */
    Step next(long now) {
        Waiting head = mWaiting.peekFirst();
        if (head != null) {
            if (!head.passed) {
                // After the last look a key that never passed is given up.
                head.passed = match(head) || (head.look > 0 && mDone >= head.look);
            }
            if (!head.passed && head.look == 0 && now >= head.deadline) {
                // The key may sit in a busy app, which will hand it over before it answers.
                head.look = mStarted + 1;
            }
            if (head.passed && mDone >= mSettleAt && now >= mStaleUntil) {
                mWaiting.removeFirst();
                mUnconfirmed.addLast(mStarted + 1);
                return Step.APPLY;
            }
        }
        if (mStarted == mDone && wantsConfirm(head)) {
            mStarted++;
            return Step.CONFIRM;
        }
        return Step.WAIT;
    }

    /**
     * The confirm that was under way finished. {@code open} is false if the answer shows that
     * the app has closed the editor's connection. Returns how many operations the app has now
     * run, oldest first.
     *
     * Ask {@link #next} again from a later message, not from the one that brought the answer.
     * A key that the app handed over before it answered then gets seen first.
     */
    int confirmed(boolean open, long now) {
        mDone++;
        if (!open) {
            mStaleUntil = now + EDITOR_WAIT_MILLIS;
        }
        int ran = 0;
        while (!mUnconfirmed.isEmpty() && mUnconfirmed.peekFirst() <= mDone) {
            mUnconfirmed.removeFirst();
            ran++;
        }
        return ran;
    }

    /**
     * An editor started or finished input, so there is no closed connection to wait out. The app
     * may have moved on again since, so the new connection has to answer one confirm first.
     */
    void editorChanged() {
        mStaleUntil = 0;
        mSettleAt = Math.max(mSettleAt, mStarted + 1);
    }

    /** When {@link #next} can change its answer without an event, or NEVER. */
    long wake(long now) {
        Waiting head = mWaiting.peekFirst();
        if (head == null) {
            return NEVER;
        }
        if (now < mStaleUntil) {
            return mStaleUntil;
        }
        return !head.passed && head.look == 0 ? head.deadline : NEVER;
    }

    /** Forgets everything, including a confirm that is under way. */
    void reset() {
        mSeen.clear();
        mWaiting.clear();
        mUnconfirmed.clear();
        mStarted = 0;
        mDone = 0;
        mSettleAt = 0;
        mStaleUntil = 0;
    }

    private boolean wantsConfirm(Waiting head) {
        return !mUnconfirmed.isEmpty() || mDone < mSettleAt
                || (head != null && !head.passed && head.look > mDone);
    }

    /**
     * Looks for the keys the operation names among the keys that passed: all of them, together
     * and in order, after as many others as the Mac left out. Those keys and the ones before
     * them are then forgotten. Later ones belong to the next operation.
     */
    private boolean match(Waiting head) {
        Integer[] seen = mSeen.toArray(new Integer[0]);
        int length = head.keys.length;
        for (int at = Math.min(head.skipped, MAX_SEEN - length); at + length <= seen.length; at++) {
            boolean same = true;
            for (int i = 0; i < length && same; i++) {
                same = seen[at + i] == head.keys[i];
            }
            if (same) {
                for (int i = 0; i < at + length; i++) {
                    mSeen.removeFirst();
                }
                return true;
            }
        }
        return false;
    }
}
