package org.local.emulatte.guest;

import java.util.HashMap;
import java.util.Map;

/**
 * Counts the Mac files that apps have open, across all shares. Android keeps a buffer for each one
 * until the app closes it, even if the Mac has disconnected by then. Has no Android types.
 */
final class MacFolderOpens {
    static final MacFolderOpens SHARED = new MacFolderOpens(GuestLimits.FOLDER_HANDLES);

    private final int mLimit;
    private final Map<Integer, Integer> mOpen = new HashMap<>();
    private int mTotal;

    MacFolderOpens(int limit) {
        mLimit = limit;
    }

    /** Room for one file. Closing it gives the room back unless an open file has kept it. */
    final class Room implements AutoCloseable {
        private final int mUid;
        private boolean mKept;
        private boolean mReleased;

        private Room(int uid) {
            mUid = uid;
        }

        /** Hands the room to an open file, which then has to call {@link #release}. */
        Room keep() {
            mKept = true;
            return this;
        }

        @Override
        public void close() {
            if (!mKept) {
                release();
            }
        }

        /** Gives the room back. Only the first call counts. */
        void release() {
            synchronized (MacFolderOpens.this) {
                if (!mReleased) {
                    mReleased = true;
                    mTotal--;
                    mOpen.computeIfPresent(mUid, (uid, count) -> count == 1 ? null : count - 1);
                }
            }
        }
    }

    /** Null if this app or all apps together have too many files open. */
    synchronized Room reserve(int uid) {
        int own = mOpen.getOrDefault(uid, 0);
        // Half, so one app cannot lock the others out.
        if (mTotal >= mLimit || own >= mLimit / 2) {
            return null;
        }
        mTotal++;
        mOpen.put(uid, own + 1);
        return new Room(uid);
    }
}
