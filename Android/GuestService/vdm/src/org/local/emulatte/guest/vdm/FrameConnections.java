package org.local.emulatte.guest.vdm;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;

/**
 * The frame connections of one session. A frame connection can sit in a blocking read
 * while it waits for a release, so the session must end it from outside.
 */
final class FrameConnections<T> {
    private final Set<T> mOpen = new HashSet<>();
    private boolean mClosed;

    /** Returns false once the session has closed. The caller must then refuse the stream. */
    synchronized boolean add(T connection) {
        return !mClosed && mOpen.add(connection);
    }

    synchronized void remove(T connection) {
        mOpen.remove(connection);
    }

    /** Returns the connections that were still open. Later calls return nothing. */
    synchronized List<T> close() {
        mClosed = true;
        List<T> open = new ArrayList<>(mOpen);
        mOpen.clear();
        return open;
    }
}
