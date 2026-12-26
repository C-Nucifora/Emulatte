package org.local.emulatte.guest;

import java.util.function.LongSupplier;

/** Android caches a log decision by client for one minute of uptime, across reader launches. */
final class LogRequests {
    private static final long WAIT_MS = 60_000;
    static final long IN_PROGRESS = -1;

    interface Record {
        /** Uptime when the last request ended, or zero if there was none this boot. */
        long read();
        boolean save(long uptime);
    }

    interface Request {
        void collect() throws RequestException;
    }

    private boolean mRunning;
    private long mNext;

    void run(Record record, LongSupplier uptime, long processStart, Request request)
            throws RequestException {
        synchronized (this) {
            long last = record.read();
            // If the guest died while collecting, the new process started after the interruption.
            if (last == IN_PROGRESS) {
                last = processStart;
            }
            long now = uptime.getAsLong();
            if (mRunning || now < mNext || (last != 0 && now - last < WAIT_MS)) {
                throw new RequestException("Wait one minute after the last Android log request.",
                        "log_cooldown");
            }
            if (!record.save(IN_PROGRESS)) {
                throw new RequestException("Android log unavailable.");
            }
            mRunning = true;
        }
        try {
            request.collect();
        } finally {
            synchronized (this) {
                long end = uptime.getAsLong();
                mNext = end + WAIT_MS;
                mRunning = false;
                // If this fails the marker still protects a restarted process.
                record.save(end);
            }
        }
    }
}
