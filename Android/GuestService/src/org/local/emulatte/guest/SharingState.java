package org.local.emulatte.guest;

/**
 * Whether personal content may be used now. Android is locked while it needs a PIN, pattern,
 * password or SIM PIN before anyone can go on. A keyguard that needs none of these protects
 * nothing, and Android can report one that is not on screen. Only a confirmed lock should ask the
 * Mac to prompt for an unlock.
 */
enum SharingState {
    ALLOWED, LOCKED, UNAVAILABLE;

    @FunctionalInterface
    interface Query {
        boolean get() throws Exception;
    }

    /** Asks if the keyguard is secure last, so a lock set during the check still counts. */
    static SharingState check(Query userReady, Query deviceLocked, Query keyguardShowing,
            Query keyguardSecure) {
        try {
            if (!userReady.get()) {
                return UNAVAILABLE;
            }
            return deviceLocked.get() || (keyguardShowing.get() && keyguardSecure.get())
                    ? LOCKED : ALLOWED;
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
