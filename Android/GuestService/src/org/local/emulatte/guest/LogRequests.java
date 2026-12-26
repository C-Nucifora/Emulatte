package org.local.emulatte.guest;

import java.util.function.LongSupplier;

/** Keep a later reader from inheriting Android's approval for an earlier request. */
final class LogRequests {
    private static final long APPROVAL_MS = 60_000;
    // A user build can still present the prompt for five minutes after we stop waiting.
    private static final long INTERRUPTED_MS = 300_000 + APPROVAL_MS;
    static final long IN_PROGRESS = -1;

    interface Record {
        /** Earliest safe uptime, IN_PROGRESS, or zero if there was no request this boot. */
        long read();
        boolean save(long next);
    }

    interface Request {
        void collect(Runnable readerFinished) throws RequestException;
    }

    private boolean mRunning;
    private long mNext;

    private static RequestException cooldown() {
        return new RequestException("Wait one minute after a completed Android log request"
                + " or six minutes after an interrupted one.", "log_cooldown");
    }

    void run(Record record, LongSupplier uptime, long processStart, Request request)
            throws RequestException {
        synchronized (this) {
            if (mRunning) {
                throw cooldown();
            }
            long next = record.read();
            if (next == IN_PROGRESS) {
                // The old process died during collection. Anchor the wait on this first restart.
                next = processStart + INTERRUPTED_MS;
                record.save(next);
            }
            if (uptime.getAsLong() < Math.max(mNext, next)) {
                throw cooldown();
            }
            if (!record.save(IN_PROGRESS)) {
                throw new RequestException("Android log unavailable.");
            }
            mRunning = true;
        }
        boolean[] finished = {false};
        try {
            request.collect(() -> finished[0] = true);
        } finally {
            synchronized (this) {
                mNext = uptime.getAsLong() + (finished[0] ? APPROVAL_MS : INTERRUPTED_MS);
                mRunning = false;
                // If this fails the marker still protects a restarted process.
                record.save(mNext);
            }
        }
    }
}
