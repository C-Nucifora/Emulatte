package org.local.emulatte.guest;

import java.util.function.Consumer;
import java.util.function.LongConsumer;

/**
 * Opens a listener again whenever it fails. The first wait is short, because most failures pass
 * at once. Later ones grow, so a fault that stays costs little. Has no Android types.
 */
final class ListenerRetry {
    private static final long FIRST_DELAY_MS = 500;
    private static final long MAX_DELAY_MS = 5_000;

    /** Listens until it fails, and calls {@code accepted} for each connection it hands on. */
    @FunctionalInterface
    interface Listener {
        void listen(Runnable accepted) throws Exception;
    }

    private long mDelay = FIRST_DELAY_MS;

    /** Never returns, and lets nothing out but what {@code sleep} or {@code failed} throws. */
    void run(Listener listener, Consumer<Throwable> failed, LongConsumer sleep) {
        while (true) {
            try {
                listener.listen(() -> mDelay = FIRST_DELAY_MS);
            } catch (Throwable t) {
                failed.accept(t);
            }
            long delay = mDelay;
            mDelay = Math.min(MAX_DELAY_MS, delay * 2);
            sleep.accept(delay);
        }
    }
}
