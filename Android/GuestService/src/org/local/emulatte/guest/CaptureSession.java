package org.local.emulatte.guest;

import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;

/** One lease per physical display. Late stop requests cannot stop its next owner. */
final class CaptureSession implements AutoCloseable {
    static final int CHECK_MS = 100;
    static final int TIMEOUT_MS = 5_000;
    private static final Map<Long, CaptureSession> ACTIVE = new HashMap<>();

    final int display;
    final String token = UUID.randomUUID().toString();
    private final long mStart;
    private final long mDuration;
    private volatile boolean mStopped;
    private boolean mControl;
    private boolean mProtected;
    private boolean mStarted;
    private ByteBuffer mPacked;

    private CaptureSession(int display, long start, long duration) {
        this.display = display;
        mStart = start;
        mDuration = duration;
    }

    static synchronized CaptureSession open(long display, long start, long duration)
            throws RequestException {
        if (display <= 0 || display > Integer.MAX_VALUE || duration <= 0) {
            throw new RequestException("Expected a secondary display and positive duration.", "refused");
        }
        if (ACTIVE.containsKey(display)) {
            throw new RequestException("Already capturing that display.", "busy");
        }
        CaptureSession session = new CaptureSession((int) display, start, duration);
        ACTIVE.put(display, session);
        return session;
    }

    static synchronized void stop(long display, String token) {
        CaptureSession session = ACTIVE.get(display);
        if (session != null && session.token.equals(token)) {
            session.mStopped = true;
        }
    }

    @Override
    public void close() {
        synchronized (CaptureSession.class) {
            ACTIVE.remove((long) display, this);
            mStopped = true;
        }
    }

    static RequestException unavailable() {
        return new RequestException("Android could not verify a protected display mirror.", "unavailable");
    }

    int remaining(long now, SharingState state) throws RequestException {
        if (state == SharingState.LOCKED) {
            throw new RequestException("Unlock Android to capture.", "locked");
        }
        long elapsed = now - mStart;
        long left = (mStarted ? mDuration : Math.min(mDuration, TIMEOUT_MS)) - elapsed;
        if (mStopped || state != SharingState.ALLOWED || left <= 0) {
            throw unavailable();
        }
        return (int) Math.min(left, CHECK_MS);
    }

    // Require a visible panel before making it sensitive. A blank display cannot pass.
    boolean observe(ByteBuffer pixels, int size) {
        if (!solid(pixels, size, 2, 3, 0x00ff00) || !solid(pixels, size, 13, 14, 0x00ff00)) {
            return false;
        }
        if (!mControl && solid(pixels, size, 5, 11, 0xffff00)) {
            mControl = true;
            return true;
        }
        if (mControl && solid(pixels, size, 5, 11, 0)) {
            mProtected = true;
        }
        return false;
    }

    private static boolean solid(ByteBuffer pixels, int size, int left, int right, int rgb) {
        for (int y = size * 3 / 8; y < size * 5 / 8; y++) {
            for (int x = size * left / 16; x < size * right / 16; x++) {
                int i = (y * size + x) * 4;
                int colour = (pixels.get(i) & 255) << 16 | (pixels.get(i + 1) & 255) << 8
                        | (pixels.get(i + 2) & 255);
                if (colour != rgb) return false;
            }
        }
        return true;
    }

    boolean protectedContent() {
        return mProtected;
    }

    void start() throws RequestException {
        if (mStopped || !mProtected || mStarted) throw unavailable();
        mStarted = true;
    }

    boolean started() {
        return mStarted;
    }

    /** Borrow tightly packed pixels until Image.close(). Never send row padding. */
    ByteBuffer pixels(ByteBuffer data, int width, int height, int stride) throws RequestException {
        if (width <= 0 || height <= 0 || stride < width * 4L
                || (height - 1L) * stride + width * 4L > data.remaining()) {
            throw unavailable();
        }
        int row = width * 4;
        int bytes = row * height;
        ByteBuffer rows = data.slice();
        if (stride == row) return rows.limit(bytes);
        if (mPacked == null || mPacked.capacity() < bytes) {
            mPacked = ByteBuffer.allocateDirect(bytes);
        }
        mPacked.clear();
        for (int y = 0; y < height; y++) {
            rows.limit(y * stride + row).position(y * stride);
            mPacked.put(rows);
        }
        return mPacked.flip();
    }
}
