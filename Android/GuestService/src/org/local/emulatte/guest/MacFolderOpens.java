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

    /** Returns false if this app or all apps together have too many files open. */
    synchronized boolean reserve(int uid) {
        int own = mOpen.getOrDefault(uid, 0);
        // Half, so one app cannot lock the others out.
        if (mTotal >= mLimit || own >= mLimit / 2) {
            return false;
        }
        mTotal++;
        mOpen.put(uid, own + 1);
        return true;
    }

    /** Gives the room of one file back. */
    synchronized void release(int uid) {
        mTotal--;
        mOpen.computeIfPresent(uid, (app, count) -> count == 1 ? null : count - 1);
    }
}
