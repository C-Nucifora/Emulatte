package org.local.emulatte.guest;

import java.nio.charset.StandardCharsets;

/** Host-JVM tests for ClipboardFilter. Run them with run.sh, which needs only a JDK. */
final class ClipboardFilterTest {
    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("filter: accepts a single non-sensitive plain text item", () -> {
            check(ClipboardFilter.descriptionAllowed(1, "text/plain", false));
            equal("hello", ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, "hello"));
            // CharSequence subclasses such as StringBuilder are flattened to String.
            equal("abc", ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false,
                    new StringBuilder("abc")));
        });

        test("loop guard: rejects clips marked sensitive like clipboard.set writes", () -> {
            check(!ClipboardFilter.descriptionAllowed(1, "text/plain", true));
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", true, 1, false, false, false, false, "from Mac") == null);
        });

        test("filter: rejects non-plain MIME types, multiple MIME types and multiple items", () -> {
            for (String mime : new String[] {null, "", "text/html", "text/uri-list", "image/png"}) {
                check(!ClipboardFilter.descriptionAllowed(1, mime, false));
                check(ClipboardFilter.eligibleText(
                        1, mime, false, 1, false, false, false, false, "x") == null);
            }
            for (int mimeCount : new int[] {0, 2, -1}) {
                check(!ClipboardFilter.descriptionAllowed(mimeCount, "text/plain", false));
                check(ClipboardFilter.eligibleText(
                        mimeCount, "text/plain", false, 1, false, false, false, false, "x")
                        == null);
            }
            for (int itemCount : new int[] {0, 2, -1}) {
                check(ClipboardFilter.eligibleText(
                        1, "text/plain", false, itemCount, false, false, false, false, "x")
                        == null);
            }
        });

        test("filter: rejects URIs, intents, intent senders, HTML and empty text", () -> {
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, true, false, false, false, "x") == null);
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, true, false, false, "x") == null);
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, true, false, "x") == null);
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, true, "x") == null);
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, "") == null);
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, null) == null);
        });

        test("size: UTF-8 byte check matches String.getBytes for every character width", () -> {
            String[] samples = {
                "a",
                "é",
                "日",
                "😀",
                "aé日😀",
                "\uD83D", // lone high surrogate -> 1 byte '?' in UTF-8
                "\uDE00", // lone low surrogate -> 1 byte '?' in UTF-8
                "\uD83D\uD83D\uDE00", // lone high + valid pair -> 1 + 4 = 5 bytes
            };
            for (String sample : samples) {
                int utf8Len = sample.getBytes(StandardCharsets.UTF_8).length;
                check(ClipboardFilter.utf8WithinLimit(sample, utf8Len));
                check(ClipboardFilter.utf8WithinLimit(sample, utf8Len + 1));
                check(!ClipboardFilter.utf8WithinLimit(sample, utf8Len - 1));
            }
            check(!ClipboardFilter.utf8WithinLimit("a", -1));
        });

        test("size: MAX_TEXT_BYTES clip passes and one byte over is dropped", () -> {
            String exactAscii = "a".repeat(ClipboardFilter.MAX_TEXT_BYTES);
            equal(exactAscii, ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, exactAscii));
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, exactAscii + "a")
                    == null);

            // 262,144 4-byte emoji = exactly 1,048,576 UTF-8 bytes (524,288 UTF-16 chars).
            String exactEmoji = "😀".repeat(ClipboardFilter.MAX_TEXT_BYTES / 4);
            equal(ClipboardFilter.MAX_TEXT_BYTES,
                    exactEmoji.getBytes(StandardCharsets.UTF_8).length);
            equal(exactEmoji, ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, exactEmoji));
            check(ClipboardFilter.eligibleText(
                    1, "text/plain", false, 1, false, false, false, false, exactEmoji + "x")
                    == null);
        });

        test("state: pre-watch clip and late classifier callback are suppressed", () -> {
            ClipboardFilter filter = new ClipboardFilter();
            baseline(filter, 1_000L);
            ClipboardFilter.Poll initial = filter.beginPoll();
            check(!initial.needsBaseline() && !initial.dirty());
            equal(1_000L, initial.lastTimestamp());

            // Late classification callback for the pre-watch clip carries the same timestamp.
            filter.clipChanged();
            ClipboardFilter.Poll preWatch = filter.beginPoll();
            check(preWatch.dirty());
            check(ClipboardFilter.isDuplicateTimestamp(1_000L, preWatch.lastTimestamp()));

            // A new copy arrives with a fresh timestamp and gets seq 1.
            filter.clipChanged();
            ClipboardFilter.Poll first = filter.beginPoll();
            check(first.dirty());
            check(!ClipboardFilter.isDuplicateTimestamp(2_000L, first.lastTimestamp()));
            equal(1L, filter.commit(first.generation(), 2_000L, true));

            // Classification follow-up for seq 1 carries timestamp 2000 and is skipped.
            filter.clipChanged();
            ClipboardFilter.Poll dup = filter.beginPoll();
            check(ClipboardFilter.isDuplicateTimestamp(2_000L, dup.lastTimestamp()));

            // Re-copying identical text later gets a new timestamp and seq 2.
            filter.clipChanged();
            ClipboardFilter.Poll second = filter.beginPoll();
            check(!ClipboardFilter.isDuplicateTimestamp(3_000L, second.lastTimestamp()));
            equal(2L, filter.commit(second.generation(), 3_000L, true));
        });

        test("state: zero timestamp is never treated as a duplicate", () -> {
            check(!ClipboardFilter.isDuplicateTimestamp(0L, 0L));
            check(!ClipboardFilter.isDuplicateTimestamp(0L, 1_000L));
            check(!ClipboardFilter.isDuplicateTimestamp(1_000L, 0L));
            check(ClipboardFilter.isDuplicateTimestamp(1_000L, 1_000L));
        });

        test("state: locked state drops changes and post-unlock baseline hides old clips", () -> {
            ClipboardFilter filter = new ClipboardFilter();
            filter.setLocked();
            check(!filter.isUnlocked());

            // Changes while locked are ignored.
            filter.clipChanged();
            ClipboardFilter.Poll lockedPoll = filter.beginPoll();
            check(lockedPoll.needsBaseline() && !lockedPoll.dirty());

            // Unlock requires taking a fresh baseline before accepting new changes.
            filter.setUnlockedPendingBaseline();
            check(filter.isUnlocked());
            filter.clipChanged();
            ClipboardFilter.Poll baselinePoll = filter.beginPoll();
            check(baselinePoll.needsBaseline() && baselinePoll.dirty());
            filter.finishBaseline(baselinePoll.generation(), 5_000L);

            // Clips from while locked (ts 5000) are suppressed; a copy after unlock emits seq 1.
            filter.clipChanged();
            ClipboardFilter.Poll afterUnlock = filter.beginPoll();
            check(!afterUnlock.needsBaseline() && afterUnlock.dirty());
            check(ClipboardFilter.isDuplicateTimestamp(5_000L, afterUnlock.lastTimestamp()));
            equal(1L, filter.commit(afterUnlock.generation(), 6_000L, true));
        });

        test("state: user present invalidates work even if polling missed the lock", () -> {
            ClipboardFilter filter = new ClipboardFilter();
            baseline(filter, 1_000L);
            filter.clipChanged();
            ClipboardFilter.Poll stale = filter.beginPoll();
            filter.setUnlockedPendingBaseline();
            equal(0L, filter.commit(stale.generation(), 2_000L, true));
            ClipboardFilter.Poll unlocked = filter.beginPoll();
            check(unlocked.needsBaseline());
            equal(0L, filter.commit(unlocked.generation(), 2_000L, true));
            filter.clipChanged();
            filter.finishBaseline(unlocked.generation(), 2_000L);
            check(filter.beginPoll().dirty());
            equal(0L, filter.commit(unlocked.generation(), 2_000L, true));
            equal(1L, filter.commit(unlocked.generation(), 3_000L, true));
        });

        test("state: a callback during a read leaves the next poll to send the current clip", () -> {
            // The callback can be classification of the same clip or a newer copy.
            for (long timestamp : new long[] {2_000L, 3_000L}) {
                ClipboardFilter filter = new ClipboardFilter();
                baseline(filter, 1_000L);
                filter.clipChanged();
                ClipboardFilter.Poll reading = filter.beginPoll();
                filter.clipChanged();
                equal(0L, filter.commit(reading.generation(), 2_000L, true));

                ClipboardFilter.Poll next = filter.beginPoll();
                check(next.dirty());
                equal(1_000L, next.lastTimestamp());
                equal(1L, filter.commit(next.generation(), timestamp, true));
            }
        });

        test("state: locking during an in-flight read cancels commit and keeps seq intact", () -> {
            ClipboardFilter filter = new ClipboardFilter();
            baseline(filter, 1_000L);
            filter.clipChanged();
            ClipboardFilter.Poll inFlight = filter.beginPoll();

            // Screen locks while getPrimaryClip() is running.
            filter.setLocked();
            equal(0L, filter.commit(inFlight.generation(), 2_000L, true));

            // Denied access at commit time also suppresses emission without advancing seq.
            baseline(filter, 2_000L);
            filter.clipChanged();
            ClipboardFilter.Poll denied = filter.beginPoll();
            equal(0L, filter.commit(denied.generation(), 3_000L, false));

            // A failed final lock check also requires a fresh baseline.
            check(!filter.isUnlocked());
            filter.setUnlockedPendingBaseline();
            filter.finishBaseline(filter.beginPoll().generation(), 3_000L);
            // Next allowed copy gets seq 1.
            filter.clipChanged();
            ClipboardFilter.Poll ok = filter.beginPoll();
            equal(1L, filter.commit(ok.generation(), 4_000L, true));
        });

        test("state: skipped clips record timestamp without advancing seq", () -> {
            ClipboardFilter filter = new ClipboardFilter();
            baseline(filter, 1_000L);
            filter.clipChanged();
            ClipboardFilter.Poll poll = filter.beginPoll();
            filter.recordSkipped(poll.generation(), 7_000L);

            filter.clipChanged();
            ClipboardFilter.Poll next = filter.beginPoll();
            equal(7_000L, next.lastTimestamp());
            equal(1L, filter.commit(next.generation(), 8_000L, true));
        });

        test("state: close rejects further commits and wakes waiters", () -> {
            ClipboardFilter filter = new ClipboardFilter();
            baseline(filter, 1_000L);
            filter.clipChanged();
            ClipboardFilter.Poll poll = filter.beginPoll();
            filter.close();
            check(filter.closed());
            check(!filter.awaitWork(1));
            equal(0L, filter.commit(poll.generation(), 2_000L, true));
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    private static void baseline(ClipboardFilter filter, long timestamp) {
        filter.setUnlockedPendingBaseline();
        filter.finishBaseline(filter.beginPoll().generation(), timestamp);
    }

    private interface Body {
        void run() throws Exception;
    }

    private static void test(String name, Body body) {
        sRun++;
        try {
            body.run();
            System.out.println("ok   " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL " + name);
            t.printStackTrace(System.out);
        }
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    private static void equal(Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
