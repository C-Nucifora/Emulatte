package org.local.emulatte.guest;

/**
 * Plain-text filter, size bound and watch state for clipboard.watch. Has no Android types so the
 * host tests can run it.
 */
final class ClipboardFilter {
    static final String MIMETYPE_TEXT_PLAIN = "text/plain";

    /**
     * 1 MiB of UTF-8 text. Matches the request frame limit for clipboard.set, and stays under
     * 6.1 MiB even under worst-case JSON escaping, well inside the Mac's 16 MiB reply limit.
     */
    static final int MAX_TEXT_BYTES = 1 << 20;

    /** Snapshot of pending work taken before the connection thread reads the clipboard. */
    record Poll(long generation, boolean needsBaseline, boolean dirty, long lastTimestamp) {}

    private boolean mUnlocked;
    private boolean mNeedsBaseline = true;
    private long mLastTimestamp;
    private boolean mDirty;
    private long mGeneration;
    private long mSeq;
    private boolean mClosed;

    /**
     * Checks clip metadata before reading the clip body. Clips from clipboard.set are marked
     * sensitive, so this check blocks both private clips and Mac-to-Android echoes.
     */
    static boolean descriptionAllowed(int mimeTypeCount, String firstMimeType, boolean sensitive) {
        return mimeTypeCount == 1
                && MIMETYPE_TEXT_PLAIN.equals(firstMimeType)
                && !sensitive;
    }

    /** Returns plain text that clipboard.get would accept and that fits in MAX_TEXT_BYTES. */
    static String eligibleText(int mimeTypeCount, String firstMimeType, boolean sensitive,
            int itemCount, boolean hasUri, boolean hasIntent, boolean hasIntentSender,
            boolean hasHtml, CharSequence text) {
        return eligibleText(mimeTypeCount, firstMimeType, sensitive, itemCount,
                hasUri, hasIntent, hasIntentSender, hasHtml, text, MAX_TEXT_BYTES);
    }

    static String eligibleText(int mimeTypeCount, String firstMimeType, boolean sensitive,
            int itemCount, boolean hasUri, boolean hasIntent, boolean hasIntentSender,
            boolean hasHtml, CharSequence text, int maxBytes) {
        if (!descriptionAllowed(mimeTypeCount, firstMimeType, sensitive)
                || itemCount != 1
                || hasUri || hasIntent || hasIntentSender || hasHtml
                || text == null || text.length() == 0
                || !utf8WithinLimit(text, maxBytes)) {
            return null;
        }
        return text.toString();
    }

    /** Counts UTF-8 bytes without allocating, matching String.getBytes(UTF_8). */
    static boolean utf8WithinLimit(CharSequence text, int maxBytes) {
        if (maxBytes < 0 || text.length() > maxBytes) {
            return false;
        }
        int bytes = 0;
        int length = text.length();
        for (int i = 0; i < length; i++) {
            char c = text.charAt(i);
            if (c < 0x80) {
                bytes += 1;
            } else if (c < 0x800) {
                bytes += 2;
            } else if (Character.isHighSurrogate(c) && i + 1 < length
                    && Character.isLowSurrogate(text.charAt(i + 1))) {
                bytes += 4;
                i++;
            } else if (Character.isSurrogate(c)) {
                // StandardCharsets.UTF_8 encodes an unpaired surrogate as a 1-byte replacement.
                bytes += 1;
            } else {
                bytes += 3;
            }
            if (bytes > maxBytes) {
                return false;
            }
        }
        return true;
    }

    /** Android's text classifier can fire a second change callback with the same timestamp. */
    static boolean isDuplicateTimestamp(long timestamp, long lastTimestamp) {
        return timestamp != 0 && timestamp == lastTimestamp;
    }

    synchronized void reset(boolean unlocked, long currentTimestamp) {
        if (mClosed) {
            return;
        }
        mGeneration++;
        mUnlocked = unlocked;
        mDirty = false;
        if (unlocked) {
            mLastTimestamp = currentTimestamp;
            mNeedsBaseline = false;
        } else {
            mLastTimestamp = 0;
            mNeedsBaseline = true;
        }
        notifyAll();
    }

    synchronized void setLocked() {
        if (mClosed) {
            return;
        }
        if (mUnlocked || !mNeedsBaseline || mDirty || mLastTimestamp != 0) {
            mGeneration++;
            mUnlocked = false;
            mNeedsBaseline = true;
            mDirty = false;
            mLastTimestamp = 0;
            notifyAll();
        }
    }

    synchronized void setUnlockedPendingBaseline() {
        if (mClosed || mUnlocked) {
            return;
        }
        mGeneration++;
        mUnlocked = true;
        mNeedsBaseline = true;
        mDirty = false;
        mLastTimestamp = 0;
        notifyAll();
    }

    synchronized boolean isUnlocked() {
        return mUnlocked;
    }

    synchronized void clipChanged() {
        if (mClosed || !mUnlocked || mNeedsBaseline) {
            return;
        }
        mDirty = true;
        notifyAll();
    }

    synchronized void close() {
        mClosed = true;
        mDirty = false;
        mGeneration++;
        notifyAll();
    }

    synchronized boolean closed() {
        return mClosed;
    }

    synchronized boolean awaitWork(long idleMillis) throws InterruptedException {
        boolean hasWork = mUnlocked && (mDirty || mNeedsBaseline);
        if (!mClosed && !hasWork) {
            wait(idleMillis);
        }
        return !mClosed;
    }

    synchronized Poll beginPoll() {
        Poll poll = new Poll(mGeneration, mNeedsBaseline, mDirty, mLastTimestamp);
        mDirty = false;
        return poll;
    }

    synchronized void finishBaseline(long generation, long currentTimestamp) {
        if (!mClosed && mGeneration == generation && mUnlocked) {
            mLastTimestamp = currentTimestamp;
            mNeedsBaseline = false;
        }
    }

    synchronized void recordSkipped(long generation, long timestamp) {
        if (!mClosed && mGeneration == generation && mUnlocked) {
            mLastTimestamp = timestamp;
        }
    }

    /** Returns the new monotonic sequence number, or 0 if a lock or close overtook the read. */
    synchronized long commit(long generation, long timestamp, boolean allowed) {
        if (mClosed || mGeneration != generation || !mUnlocked || !allowed) {
            return 0;
        }
        mLastTimestamp = timestamp;
        mSeq++;
        return mSeq;
    }
}
