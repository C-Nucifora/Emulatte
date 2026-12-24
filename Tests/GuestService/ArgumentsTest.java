package org.local.emulatte.guest;

import java.time.Instant;

/** Host-JVM tests for Arguments. Run them with run.sh, which needs only a JDK. */
final class ArgumentsTest {
    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("density: only the observed secondary port can change", () -> {
            equal(72, Arguments.density(2, 3, 72, 3));
            equal(640, Arguments.density(2, 3, 640, 3));
            rejected("secondary", () -> Arguments.density(0, 3, 160, 3));
            rejected("secondary", () -> Arguments.density(2, 0, 160, 0));
            rejected("secondary", () -> Arguments.density((1L << 32) + 2, 3, 160, 3));
            rejected("available", () -> Arguments.density(2, 3, 160, -1));
            rejected("available", () -> Arguments.density(2, 3, 160, 4));
            rejected("available", () -> Arguments.density(2, (1L << 32) + 3, 160, 3));
            for (long dpi : new long[] {71, 641, (1L << 32) + 160}) {
                rejected("density", () -> Arguments.density(2, 3, dpi, 3));
            }
        });
        test("icon: a missing size keeps the original 192 px", () ->
                equal(192, Arguments.iconPixels(null)));
        test("icon: both limits and either JSON integer type are accepted", () -> {
            equal(48, Arguments.iconPixels(48));
            equal(1024, Arguments.iconPixels(1024));
            equal(512, Arguments.iconPixels(512L));
        });
        test("icon: out-of-range sizes are rejected with the value", () -> {
            // The last one is 192 if it is narrowed to an int before the check.
            for (long size : new long[] {47, 1025, 0, -192, Long.MIN_VALUE, (1L << 32) + 192}) {
                rejected(" " + size + " ", () -> Arguments.iconPixels(size));
            }
        });
        test("icon: other JSON types are rejected", () -> {
            for (Object size : new Object[] {"192", 192.0, true}) {
                rejected("must be an integer", () -> Arguments.iconPixels(size));
            }
        });
        test("clock: the range is 2026 up to, not including, 2100", () -> {
            long first = Instant.parse("2026-01-01T00:00:00Z").toEpochMilli();
            long end = Instant.parse("2100-01-01T00:00:00Z").toEpochMilli();
            equal(first, Arguments.clockMillis(first));
            equal(end - 1, Arguments.clockMillis(end - 1));
            rejected(" " + (first - 1) + " ", () -> Arguments.clockMillis(first - 1));
            rejected(" " + end + " ", () -> Arguments.clockMillis(end));
        });
        test("clock: zero, negative times and other units are rejected", () -> {
            long now = Instant.parse("2026-12-24T00:00:00Z").toEpochMilli();
            for (long value : new long[] {
                0, -now, now / 1000, now * 1000, now * 1_000_000, Long.MAX_VALUE}) {
                rejected("millis", () -> Arguments.clockMillis(value));
            }
        });
        test("clock: only known Olson IDs are accepted", () -> {
            for (String id : new String[] {"Australia/Brisbane", "America/New_York", "UTC"}) {
                equal(id, Arguments.timeZone(id));
            }
            for (String id : new String[] {
                "Mars/Olympus", "australia/brisbane", "GMT+10:00", "Australia/Brisbane "}) {
                rejected(" " + id + " ", () -> Arguments.timeZone(id));
            }
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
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
            System.out.println("FAIL " + name + ": " + t);
        }
    }

    private static void rejected(String message, Body body) throws Exception {
        try {
            body.run();
        } catch (RequestException e) {
            if (e.getMessage().contains(message)) {
                return;
            }
            throw new AssertionError("\"" + message + "\" missing from: " + e.getMessage(), e);
        }
        throw new AssertionError("expected RequestException with \"" + message + "\"");
    }

    private static void equal(Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
