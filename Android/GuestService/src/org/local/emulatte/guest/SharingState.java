package org.local.emulatte.guest;

/** A showing keyguard blocks sharing even when a swipe would dismiss it. */
enum SharingState {
    ALLOWED, LOCKED, UNAVAILABLE;

    @FunctionalInterface
    interface Query {
        boolean get() throws Exception;
    }

    static SharingState check(Query userReady, Query deviceLocked, Query keyguardShowing) {
        try {
            if (!userReady.get()) {
                return UNAVAILABLE;
            }
            return deviceLocked.get() || keyguardShowing.get() ? LOCKED : ALLOWED;
        } catch (Exception ignored) {
            return UNAVAILABLE;
        }
    }

    void require(String message) throws RequestException {
        if (this != ALLOWED) {
            throw new RequestException(message, this == LOCKED ? "locked" : null);
        }
    }
}
