package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * Counts the opens that wait for an earlier save. It has a lock of its own, because a cancelled
 * open must not stand behind a slow request to the Mac. Has no Android types.
 */
final class MacFolderWaits {
    /** The app of each open that waits. */
    private final List<Integer> mWaits = new ArrayList<>();

    /** Returns false if this app or all apps together have too many opens waiting. */
    synchronized boolean start(int uid) {
        if (mWaits.size() >= GuestLimits.FOLDER_SAVE_WAITS
                || Collections.frequency(mWaits, uid) >= GuestLimits.FOLDER_SAVE_WAITS_PER_APP) {
            return false;
        }
        return mWaits.add(uid);
    }

    synchronized void end(int uid) {
        mWaits.remove((Integer) uid);
    }
}
