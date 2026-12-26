package org.local.emulatte.guest;

import java.nio.ByteBuffer;
import java.util.UUID;

/** One lease across all displays. Late stop requests cannot stop its next owner. */
final class CaptureSession implements AutoCloseable {
    static final int CHECK_MS = 100;
    static final int TIMEOUT_MS = 5_000;
    static final int MAX_DURATION_MS = 3_600_000;
    private static CaptureSession sActive;

    enum Probe { INITIAL, SENSITIVE, MIRROR, VERIFIED }

    final int display;
    final CaptureTrace trace;
    final String token = UUID.randomUUID().toString();
    private final long mStart;
    private final long mDuration;
    private volatile boolean mStopped;
    private Probe mProbe = Probe.INITIAL;
    private boolean mStarted;
    private ByteBuffer mPacked;

    private CaptureSession(int display, long start, long duration, CaptureTrace trace) {
        this.trace = trace;
        this.display = display;
        mStart = start;
        mDuration = duration;
    }

    static CaptureSession open(long display, long start, long duration) throws RequestException {
        return open(display, start, duration, new CaptureTrace(null));
    }

    static synchronized CaptureSession open(long display, long start, long duration, CaptureTrace trace)
            throws RequestException {
        if (display <= 0 || display > Integer.MAX_VALUE || duration <= 0 || duration > MAX_DURATION_MS) {
            throw new RequestException("Expected a secondary display and 1 to 3600000 ms.", "refused");
        }
        if (sActive != null) {
            throw new RequestException("Another capture is active.", "busy");
        }
        CaptureSession session = new CaptureSession((int) display, start, duration, trace);
        sActive = session;
        return session;
    }

    static synchronized void stop(long display, String token) {
        CaptureSession session = sActive;
        if (session != null && session.display == display && session.token.equals(token)) {
            session.mStopped = true;
        }
    }

    @Override
    public void close() {
        synchronized (CaptureSession.class) {
            if (sActive == this) sActive = null;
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
        if (mStopped) throw trace.unavailable("stopped");
        if (state != SharingState.ALLOWED) throw trace.unavailable("sharing_state");
        if (left <= 0) throw trace.unavailable(mStarted ? "duration" : "startup_deadline");
        return (int) Math.min(left, CHECK_MS);
    }

    // The blue edge vanishes in the same draw that marks the yellow panel sensitive.
    // A queued image from before that draw cannot trigger mirror creation.
    Probe observe(ByteBuffer pixels, int size) throws RequestException {
        if (region(pixels, size, 2, 3) == 0x00ff00 && region(pixels, size, 13, 14) == 0x00ff00) {
            int centre = region(pixels, size, 5, 11);
            if (centre == 0) {
                if (mProbe != Probe.MIRROR) throw trace.unavailable("already_black");
                mProbe = Probe.VERIFIED;
            } else if (centre == 0xffff00) {
                if (mProbe == Probe.INITIAL && region(pixels, size, 4, 5) == 0x0000ff) {
                    mProbe = Probe.SENSITIVE;
                } else if (mProbe == Probe.SENSITIVE && region(pixels, size, 4, 5) == 0xffff00) {
                    mProbe = Probe.MIRROR;
                }
            }
        }
        return mProbe;
    }

    static int region(ByteBuffer pixels, int size, int left, int right) {
        int rgb = -1;
        for (int y = size * 3 / 8; y < size * 5 / 8; y++) {
            for (int x = size * left / 16; x < size * right / 16; x++) {
                int i = (y * size + x) * 4;
                int colour = (pixels.get(i) & 255) << 16 | (pixels.get(i + 1) & 255) << 8
                        | (pixels.get(i + 2) & 255);
                if (rgb < 0) rgb = colour;
                else if (colour != rgb) return -1;
            }
        }
        return rgb;
    }

    void start() throws RequestException {
        if (mStopped || mProbe != Probe.VERIFIED || mStarted) throw trace.unavailable("invalid_start");
        mStarted = true;
    }

    boolean started() {
        return mStarted;
    }

    /** Borrow tightly packed pixels until Image.close(). Never send row padding. */
    ByteBuffer pixels(ByteBuffer data, int width, int height, int stride) throws RequestException {
        if (width <= 0 || height <= 0 || stride < width * 4L
                || (height - 1L) * stride + width * 4L > data.remaining()) {
            throw trace.unavailable("pixel_stride");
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
