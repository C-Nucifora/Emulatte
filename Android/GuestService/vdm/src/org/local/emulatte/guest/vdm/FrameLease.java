package org.local.emulatte.guest.vdm;

/** A retired reader lives until its sole consumer has finished with the buffer. */
final class FrameLease {
    enum Retirement { DESTROY, WAKE, NONE }

    private final long mWindow;
    private final long mGeneration;
    private long mSequence;
    private boolean mOutstanding;
    private boolean mAttached;
    private boolean mRetired;

    FrameLease(long window, long generation) {
        mWindow = window;
        mGeneration = generation;
    }

    synchronized void attach(long generation) {
        if (mRetired || mAttached || generation != mGeneration) {
            throw new IllegalArgumentException("stale or busy frame stream");
        }
        mAttached = true;
    }

    synchronized long publish() {
        if (!mAttached || mOutstanding) {
            throw new IllegalStateException("no free frame slot");
        }
        if (mRetired) {
            return 0;
        }
        mOutstanding = true;
        return ++mSequence;
    }

    synchronized boolean release(long window, long generation, long sequence) {
        if (!mOutstanding || window != mWindow || generation != mGeneration
                || mSequence != sequence) {
            return false;
        }
        mOutstanding = false;
        return true;
    }

    synchronized Retirement retire() {
        if (mRetired) return Retirement.NONE;
        mRetired = true;
        return mAttached ? Retirement.WAKE : Retirement.DESTROY;
    }

    synchronized boolean detach() {
        if (!mAttached) return false;
        mAttached = false;
        mOutstanding = false;
        return mRetired;
    }
}
