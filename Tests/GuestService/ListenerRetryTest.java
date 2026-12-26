package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;

/** Host-JVM tests for the listener's waits, on a clock that only the waits move. */
final class ListenerRetryTest {
    private static final class Stop extends Error {
        private static final long serialVersionUID = 1L;
    }

    /** Each entry is the number of connections before the listener fails. */
    private static void test(String name, List<Long> starts, Integer... connections) {
        long[] now = {0};
        List<Long> started = new ArrayList<>();
        List<Throwable> failures = new ArrayList<>();
        try {
            new ListenerRetry().run(accepted -> {
                int attempt = started.size();
                started.add(now[0]);
                for (int i = 0; i < connections[attempt]; i++) {
                    accepted.run();
                }
                // Errors must not end the thread either.
                if (attempt % 2 == 0) {
                    throw new java.io.IOException();
                }
                throw new UnsatisfiedLinkError();
            }, failure -> {
                failures.add(failure);
                // Without a wait between them the attempts would never stop.
                if (failures.size() > connections.length) {
                    throw new AssertionError(name + ": no wait after a failure");
                }
            }, millis -> {
                now[0] += millis;
                if (started.size() == connections.length) {
                    throw new Stop();
                }
            });
        } catch (Stop expected) {
            // The real loop has no end.
        }
        if (!started.equals(starts) || failures.size() != connections.length) {
            throw new AssertionError(name + ": " + started);
        }
        System.out.println("ok   listener: " + name);
    }

    public static void main(String[] args) {
        test("waits 0.5, 1, 2, 4 and then 5 seconds",
                List.of(0L, 500L, 1_500L, 3_500L, 7_500L, 12_500L, 17_500L), 0, 0, 0, 0, 0, 0, 0);
        test("a connection starts the waits again",
                List.of(0L, 500L, 1_500L, 3_500L, 4_000L, 5_000L, 5_500L), 0, 0, 0, 1, 0, 9, 0);
    }
}
