package org.local.emulatte.guest;

final class LogRequestsTest implements LogRequests.Record {
    private long mNow = 100;
    private long mEnd;
    private LogRequests mRequests = new LogRequests();

    public static void main(String[] args) throws RequestException {
        new LogRequestsTest().test();
        System.out.println("pass: log requests cannot reuse approval");
    }

    private void test() throws RequestException {
        run(() -> {
            mNow += 61_000;
            refused();
        });
        long end = mNow;
        refused();
        mRequests = new LogRequests();
        mNow = end + 59_999;
        refused();
        mNow++;
        try {
            run(() -> { throw new RequestException("disconnect"); });
            throw new AssertionError("lost disconnect");
        } catch (RequestException expected) {
            if (expected.getCode() != null) throw expected;
        }
        refused();
        mNow += 60_000;
        run(() -> {});

        mRequests = new LogRequests();
        mEnd = LogRequests.IN_PROGRESS;
        mNow = 60_009;
        refused();
        mNow++;
        run(() -> {});
    }

    private void refused() throws RequestException {
        try {
            run(() -> { throw new AssertionError("opened the log reader"); });
            throw new AssertionError("no refusal");
        } catch (RequestException e) {
            if (!"log_cooldown".equals(e.getCode())) throw e;
        }
    }

    private void run(LogRequests.Request request) throws RequestException {
        mRequests.run(this, () -> mNow, 10, request);
    }

    @Override
    public long read() {
        return mEnd;
    }

    @Override
    public boolean save(long end) {
        mEnd = end;
        return true;
    }
}
