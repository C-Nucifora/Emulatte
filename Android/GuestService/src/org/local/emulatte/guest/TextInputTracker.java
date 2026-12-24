package org.local.emulatte.guest;

import java.util.ArrayDeque;

/**
 * Works out where the editor's caret should be after each thing the Mac types, without reading
 * the editor's text. The service uses this to delete only what the Mac typed and to notice when
 * something else moved the caret.
 *
 * Offsets and lengths are UTF-16 units, as in InputConnection. Times are milliseconds from any
 * steady clock. Use from one thread.
 */
final class TextInputTracker {
    /** An editor that reports its selection confirms new typing well within this time. */
    static final long CONFIRM_MILLIS = 500;

    private static final int UNKNOWN = -1;
    private static final int MAX_EXPECTED = 32;

    private record Selection(int start, int end) {}

    /** The selection after everything applied so far. */
    private int mStart = UNKNOWN;
    private int mEnd = UNKNOWN;
    /** The selection in the editor's latest report. */
    private int mReportedStart = UNKNOWN;
    private int mReportedEnd = UNKNOWN;
    /** Length of the composing text, or UNKNOWN when nothing is composing. */
    private int mComposing = UNKNOWN;
    private int mComposingStart = UNKNOWN;
    /** Units just before the caret, or before the composing text, that the Mac typed. */
    private int mTyped;
    /** Selections the editor has yet to report, oldest first. */
    private final ArrayDeque<Selection> mExpected = new ArrayDeque<>();
    /** When the editor came to owe a report, or UNKNOWN if it owes none. */
    private long mDueSince = UNKNOWN;
    /** The editor has confirmed typing before, so its silence means something. */
    private boolean mReports;

    /** A new editor. Pass what EditorInfo gave, which is -1 when the editor did not say. */
    void start(int selStart, int selEnd) {
        forget();
        mReports = false;
        adopt(selStart, selEnd);
    }

    /**
     * The same editor started input again, usually because the app changed its text. The app
     * keeps the composing text as ordinary text. Returns true if the Mac's typing is no longer
     * known to sit before the caret.
     */
    boolean restart(int selStart, int selEnd) {
        finished();
        boolean same = known() && Math.min(selStart, selEnd) == mStart
                && Math.max(selStart, selEnd) == mEnd;
        mExpected.clear();
        mDueSince = UNKNOWN;
        if (same) {
            mReportedStart = mStart;
            mReportedEnd = mEnd;
            return false;
        }
        boolean lost = mTyped > 0;
        mTyped = 0;
        adopt(selStart, selEnd);
        return lost;
    }

    /** Text replaced the composing text or the selection, and the caret now follows it. */
    void committed(int length, long now) {
        inserted(length, false, now);
    }

    /** As {@link #committed}, but the text is now the composing text. */
    void composed(int length, long now) {
        inserted(length, true, now);
    }

    /** The composing text became ordinary text where it was. */
    void finished() {
        if (mComposing == UNKNOWN) {
            return;
        }
        if (mComposingStart == UNKNOWN) {
            mTyped = 0;
        } else if (mStart == mEnd && mStart >= mComposingStart
                && mStart <= mComposingStart + mComposing) {
            mTyped += mStart - mComposingStart;
        } else {
            mTyped += mComposing;
        }
        mComposing = UNKNOWN;
        mComposingStart = UNKNOWN;
    }

    /** The service put the caret at this place inside the composing text. */
    void selected(int start, int end, long now) {
        expect(start, end, now);
    }

    /** Whether the editor holds composing text that an operation put there. */
    boolean composing() {
        return mComposing != UNKNOWN;
    }

    /** Where the composing text starts, or -1 if that is not known. */
    int composingStart() {
        return mComposing == UNKNOWN ? UNKNOWN : mComposingStart;
    }

    /**
     * Whether the units before the caret are the Mac's own typing, as far as the editor has
     * said. Finish the composing text first. A false answer forgets the typing so far.
     */
    boolean canDelete(int before, long now) {
        if (mReports && mDueSince != UNKNOWN && now - mDueSince > CONFIRM_MILLIS) {
            // The editor turned the typing down or changed it, so the caret is anyone's guess.
            int composing = mComposing;
            forget();
            mComposing = composing;
            return false;
        }
        if (mComposing != UNKNOWN || before > mTyped || mStart != mEnd) {
            mTyped = 0;
            return false;
        }
        return true;
    }

    void deleted(int before, long now) {
        mTyped -= before;
        int caret = known() && mStart >= before ? mStart - before : UNKNOWN;
        expect(caret, caret, now);
    }

    /** A key or an editor action reached the editor. Nobody can predict what it did. */
    void disturbed() {
        forget();
    }

    /**
     * The editor reported its selection. Returns true if this loses typing or composing text
     * that the Mac still counts on, because nothing above explains the change.
     */
    boolean reported(int selStart, int selEnd, long now) {
        int start = Math.min(selStart, selEnd);
        int end = Math.max(selStart, selEnd);
        boolean counted = mTyped > 0 || mComposing != UNKNOWN;
        if (start < 0) {
            int composing = mComposing;
            forget();
            mComposing = composing;
            return counted;
        }
        mReportedStart = start;
        mReportedEnd = end;
        int position = 0;
        for (Selection expected : mExpected) {
            position++;
            if (expected.start() == start && expected.end() == end) {
                for (int i = 0; i < position; i++) {
                    mExpected.removeFirst();
                }
                mReports = true;
                // Count the wait for the rest from this sign of life. If the caret is due to
                // end up here again, the editor may have nothing more to say.
                Selection last = mExpected.peekLast();
                boolean settled = last == null || (last.start() == start && last.end() == end);
                mDueSince = settled ? UNKNOWN : now;
                return false;
            }
        }
        if (mExpected.isEmpty() && start == mStart && end == mEnd) {
            return false;
        }
        boolean first = !known();
        mExpected.clear();
        mDueSince = UNKNOWN;
        mStart = start;
        mEnd = end;
        if (first) {
            // The first word on where the caret is. It contradicts nothing.
            return false;
        }
        mTyped = 0;
        mComposingStart = UNKNOWN;
        return counted;
    }

    private void inserted(int length, boolean composing, long now) {
        boolean wasComposing = mComposing != UNKNOWN;
        int at = wasComposing ? mComposingStart : mStart;
        if (wasComposing ? at == UNKNOWN : mStart != mEnd) {
            // The text went over a selection, or over composing text that has moved.
            mTyped = 0;
        }
        if (composing) {
            mComposing = length;
            mComposingStart = at;
        } else {
            mComposing = UNKNOWN;
            mComposingStart = UNKNOWN;
            mTyped += length;
        }
        int caret = at == UNKNOWN ? UNKNOWN : at + length;
        expect(caret, caret, now);
    }

    private void expect(int start, int end, long now) {
        if (start < 0 || end < start) {
            mExpected.clear();
            mDueSince = UNKNOWN;
            mStart = UNKNOWN;
            mEnd = UNKNOWN;
            return;
        }
        if (start != mStart || end != mEnd) {
            if (mExpected.size() == MAX_EXPECTED) {
                mExpected.removeFirst();
            }
            mExpected.addLast(new Selection(start, end));
            if (start == mReportedStart && end == mReportedEnd) {
                // Back where the editor last said the caret was. It has nothing new to report.
                mDueSince = UNKNOWN;
            } else if (mDueSince == UNKNOWN) {
                mDueSince = now;
            }
        }
        mStart = start;
        mEnd = end;
    }

    private boolean known() {
        return mStart != UNKNOWN;
    }

    private void adopt(int selStart, int selEnd) {
        int start = Math.min(selStart, selEnd);
        boolean valid = start >= 0;
        mStart = valid ? start : UNKNOWN;
        mEnd = valid ? Math.max(selStart, selEnd) : UNKNOWN;
        mReportedStart = mStart;
        mReportedEnd = mEnd;
    }

    private void forget() {
        mTyped = 0;
        mComposing = UNKNOWN;
        mComposingStart = UNKNOWN;
        mExpected.clear();
        mDueSince = UNKNOWN;
        mStart = UNKNOWN;
        mEnd = UNKNOWN;
        mReportedStart = UNKNOWN;
        mReportedEnd = UNKNOWN;
    }
}
