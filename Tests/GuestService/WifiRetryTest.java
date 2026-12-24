package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;

final class WifiRetryTest {
    public static void main(String[] args) {
        check("unavailable", mayConnect -> false, List.of(5_000L, 10_000L, 20_000L));
        check("framework failure", mayConnect -> {
            throw new IllegalStateException();
        }, List.of(5_000L, 10_000L, 20_000L));
        check("already settled", mayConnect -> true, List.of());
        check("first explicit join", mayConnect -> mayConnect, List.of(5_000L, 10_000L));
        System.out.println("ok   Wi-Fi backoff and early exit");
    }

    private static void check(String name, WifiRetry.Attempt attempt, List<Long> expected) {
        List<Long> sleeps = new ArrayList<>();
        List<Boolean> joins = new ArrayList<>();
        WifiRetry.run(mayConnect -> {
            joins.add(mayConnect);
            return attempt.isSettled(mayConnect);
        }, sleeps::add);
        if (!sleeps.equals(expected)
                || !joins.equals(List.of(false, false, true, true).subList(0, expected.size() + 1))) {
            throw new AssertionError(name + " sleeps=" + sleeps + " joins=" + joins);
        }
    }
}
