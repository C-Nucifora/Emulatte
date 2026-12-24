package org.local.emulatte.guest;

import java.util.function.LongConsumer;

/** A missing wlan0 can trigger Android's Wi-Fi recovery on every enable request. */
final class WifiRetry {
    private static final long[] DELAYS_MS = {0, 5_000, 10_000, 20_000};

    interface Attempt {
        boolean isSettled(boolean mayConnect);
    }

    static void run(Attempt attempt, LongConsumer sleep) {
        for (int i = 0; i < DELAYS_MS.length; i++) {
            if (i > 0) {
                sleep.accept(DELAYS_MS[i]);
            }
            try {
                // Give Android the first two checks to rejoin a saved network.
                if (attempt.isSettled(i >= 2)) {
                    return;
                }
            } catch (Throwable ignored) {
                // A failed framework call costs one attempt. Keep the persistent service alive.
            }
        }
    }

    private WifiRetry() {}
}
