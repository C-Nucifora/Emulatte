package org.local.emulatte.guest;

final class LogRequestsTest implements LogRequests.Record {
    private long mNow = 100;
    private long mStart = 10;
    private long mNext;
    private LogRequests mRequests = new LogRequests();

    public static void main(String[] args) throws RequestException {
        new LogRequestsTest().test();
        System.out.println("pass: log requests cannot reuse approval");
    }

    private void test() throws RequestException {
        run(finished -> {
            mNow += 61_000;
            refused();
            finished.run();
            mNow += 500; // Streaming counts toward the request, not the wait.
        });
        waitUntilLastMillisecond(60_000);
        disconnect(false);
        waitUntilLastMillisecond(360_000);
        disconnect(true);
        waitUntilLastMillisecond(60_000);
        run(Runnable::run);

        // Process death before the final callback leaves only the in-progress marker.
        mNext = LogRequests.IN_PROGRESS;
        restart();
        waitUntilLastMillisecond(360_000);
        run(Runnable::run);
    }

    private void disconnect(boolean afterReader) throws RequestException {
        try {
            run(finished -> {
                mNow += 20_000;
                if (afterReader) finished.run();
                throw new RequestException("disconnect");
            });
            throw new AssertionError("lost disconnect");
        } catch (RequestException expected) {
            if (!"disconnect".equals(expected.getMessage())) throw expected;
        }
    }

    private void waitUntilLastMillisecond(long delay) throws RequestException {
        refused();
        mNow += delay - 1;
        refused();
        restart();
        refused();
        mNow++;
    }

    private void restart() {
        mRequests = new LogRequests();
        mStart = mNow;
    }

    private void refused() throws RequestException {
        try {
            run(finished -> { throw new AssertionError("opened the log reader"); });
            throw new AssertionError("no refusal");
        } catch (RequestException e) {
            if (!"log_cooldown".equals(e.getCode())) throw e;
        }
    }

    private void run(LogRequests.Request request) throws RequestException {
        mRequests.run(this, () -> mNow, mStart, request);
    }

    @Override
    public long read() {
        return mNext;
    }

    @Override
    public boolean save(long next) {
        mNext = next;
        return true;
    }
}
