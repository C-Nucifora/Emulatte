package org.local.emulatte.guest;

/** Only a confirmed lock should ask the Mac to prompt for an unlock. */
enum SharingState {
    ALLOWED, LOCKED, UNAVAILABLE;

    @FunctionalInterface
    interface Query {
        boolean get() throws Exception;
    }

    static SharingState check(Query userReady, Query deviceLocked, Query keyguardLocked) {
        try {
            if (!userReady.get()) {
                return UNAVAILABLE;
            }
            return deviceLocked.get() || keyguardLocked.get() ? LOCKED : ALLOWED;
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
