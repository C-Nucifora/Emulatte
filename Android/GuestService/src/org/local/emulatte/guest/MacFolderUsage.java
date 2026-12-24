package org.local.emulatte.guest;

import java.util.HashMap;
import java.util.Map;

/** Counts what each app uses in one shared folder. The session's monitor protects it. */
final class MacFolderUsage {
    private final Map<String, Integer> mHandles = new HashMap<>();
    private final Map<Integer, Integer> mCreated = new HashMap<>();

    boolean mayOpen(int uid) {
        int own = 0;
        for (int owner : mHandles.values()) {
            if (owner == uid) {
                own++;
            }
        }
        return mHandles.size() < GuestLimits.FOLDER_HANDLES
                && own < GuestLimits.FOLDER_HANDLES_PER_APP;
    }

    /** Returns false if the Mac reused a handle that is still open. */
    boolean opened(String handle, int uid) {
        return mHandles.putIfAbsent(handle, uid) == null;
    }

    boolean isOpen(String handle) {
        return mHandles.containsKey(handle);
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
