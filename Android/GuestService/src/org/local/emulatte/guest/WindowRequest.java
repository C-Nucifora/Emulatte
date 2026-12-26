package org.local.emulatte.guest;

import java.io.IOException;
import java.io.InputStream;
import java.net.SocketTimeoutException;
import java.util.function.LongSupplier;

/** One deadline for the engine's port byte, frame length and entire first payload. */
final class WindowRequest extends InputStream {
    static final int TIMEOUT_MS = 5_000;

    interface Timeout {
        void set(long millis) throws IOException;
    }

    private final InputStream mIn;
    private final LongSupplier mNow;
    private final Timeout mTimeout;
    private final long mDeadline;
    private final byte[] mByte = new byte[1];

    WindowRequest(InputStream in, LongSupplier now, Timeout timeout, long accepted) {
        mIn = in;
        mNow = now;
        mTimeout = timeout;
        mDeadline = accepted + TIMEOUT_MS;
    }

    @Override
    public int read() throws IOException {
        return read(mByte, 0, 1) < 0 ? -1 : Byte.toUnsignedInt(mByte[0]);
    }

    @Override
    public int read(byte[] bytes, int offset, int count) throws IOException {
        if (count == 0) {
            return 0;
        }
        long left = mDeadline - mNow.getAsLong();
        if (left <= 0) {
            throw new SocketTimeoutException();
        }
        mTimeout.set(left);
        int n = mIn.read(bytes, offset, count);
        // Android FileInputStream can return zero when SO_RCVTIMEO expires.
        if (n == 0 || mNow.getAsLong() >= mDeadline) {
            throw new SocketTimeoutException();
        }
        return n;
    }

    void finish() throws IOException {
        mTimeout.set(0);
    }
}
