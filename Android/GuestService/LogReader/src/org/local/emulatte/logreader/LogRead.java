package org.local.emulatte.logreader;

import java.io.IOException;

/** The activity can close on the main thread while the worker waits for log access. */
final class LogRead {
    private volatile boolean mClosed;
    private int mSize = -1;

    void close() {
        mClosed = true;
    }

    void checkOpen() throws IOException {
        if (mClosed) {
            throw new IOException("Reader closed");
        }
    }

    void complete(int size) {
        mSize = size;
    }

    /** Zero confirms an empty log. A negative size tells the guest to discard the read. */
    int finalSize() {
        return mClosed ? -1 : mSize;
    }
}
