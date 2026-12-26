package org.local.emulatte.guest;

import java.util.function.LongSupplier;

/** All Downloads imports share the primary volume. Count only bytes still to be written. */
final class DownloadSpace implements AutoCloseable {
    private static long sOutstanding;

    private final LongSupplier mUsable;
    private final long mReserve;
    private long mRemaining;

    static synchronized DownloadSpace claim(long size, LongSupplier usable, long reserve)
            throws RequestException {
        long free = usable.getAsLong();
        if (size < 0 || reserve < 0 || free < reserve || size > free - reserve - sOutstanding) {
            throw full();
        }
        sOutstanding += size;
        return new DownloadSpace(size, usable, reserve);
    }

    private DownloadSpace(long size, LongSupplier usable, long reserve) {
        mRemaining = size;
        mUsable = usable;
        mReserve = reserve;
    }

    void written(long bytes) {
        synchronized (DownloadSpace.class) {
            mRemaining -= bytes;
            sOutstanding -= bytes;
        }
    }

    /** Another app may have consumed space while we waited for the host. */
    void check() throws RequestException {
        long usable = mUsable.getAsLong();
        if (usable < mReserve || mRemaining > usable - mReserve) {
            throw full();
        }
    }

    @Override public void close() {
        written(mRemaining);
    }

    private static RequestException full() {
        return new RequestException("Not enough free space in Android Downloads.");
    }
}
