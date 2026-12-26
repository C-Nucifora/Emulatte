package org.local.emulatte.guest;

import java.util.HashMap;
import java.util.Map;

/**
 * Tracks the open handles and what each app creates in one shared folder. The session's monitor
 * protects it.
 */
final class MacFolderUsage {
    /** Open handles and their files. */
    private final Map<String, String> mHandles = new HashMap<>();
    /** The handle that emptied a file last. The Mac saves the new contents when it closes. */
    private final Map<String, String> mReplacing = new HashMap<>();
    private final Map<Integer, Integer> mCreated = new HashMap<>();

    /** Returns false if the Mac reused a handle that is still open. */
    boolean opened(String handle, String id) {
        return mHandles.putIfAbsent(handle, id) == null;
    }

    boolean isOpen(String handle) {
        return mHandles.containsKey(handle);
    }

    void emptied(String handle) {
        mReplacing.put(mHandles.get(handle), handle);
    }

    boolean isReplacing(String handle) {
        return handle.equals(mReplacing.get(mHandles.get(handle)));
    }

    void closed(String handle) {
        mReplacing.remove(mHandles.remove(handle), handle);
    }

    boolean mayCreate(int uid) {
        return mCreated.getOrDefault(uid, 0) < GuestLimits.FOLDER_CREATES_PER_APP;
    }

    void created(int uid) {
        mCreated.merge(uid, 1, Integer::sum);
    }
}
