package org.local.emulatte.guest;

import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/**
 * Tracks the open handles and what each app uses in one shared folder. The session's monitor
 * protects it.
 */
final class MacFolderUsage {
    private final Set<String> mHandles = new HashSet<>();
    private final Map<Integer, Integer> mCreated = new HashMap<>();

    /** Returns false if the Mac reused a handle that is still open. */
    boolean opened(String handle) {
        return mHandles.add(handle);
    }

    boolean isOpen(String handle) {
        return mHandles.contains(handle);
    }

    void closed(String handle) {
        mHandles.remove(handle);
    }

    boolean mayCreate(int uid) {
        return mCreated.getOrDefault(uid, 0) < GuestLimits.FOLDER_CREATES_PER_APP;
    }

    void created(int uid) {
        mCreated.merge(uid, 1, Integer::sum);
    }
}
