package org.local.emulatte.guest;

import java.util.function.LongConsumer;
import java.util.function.Supplier;

/**
 * MediaProvider throws IllegalArgumentException for the shared volume until it has attached it,
 * which can be after this service starts.
 */
final class StorageWait {
    static final long LIMIT_MILLIS = 5_000;
    static final long POLL_MILLIS = 100;

    private StorageWait() {}

    static <T> T retry(Supplier<T> call, LongConsumer sleep) {
        for (long waited = 0; ; waited += POLL_MILLIS) {
            try {
                return call.get();
            } catch (IllegalArgumentException e) {
                if (waited >= LIMIT_MILLIS) {
                    throw e;
                }
            }
            sleep.accept(POLL_MILLIS);
        }
    }
}
