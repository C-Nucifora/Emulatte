package org.local.emulatte.guest;

/** Whether the foreground user can share personal content with the Mac. */
enum SharingState {
    ALLOWED, LOCKED, UNAVAILABLE;

    @FunctionalInterface
    interface Query {
        boolean get() throws Exception;
    }

    /** Asks if the keyguard is secure last, so a lock set during the check still counts. */
    static SharingState check(Query userReady, Query deviceLocked, Query keyguardShowing,
            Query swipeDisabled, Query keyguardSecure) {
        try {
            if (!userReady.get()) {
                return UNAVAILABLE;
            }
            if (deviceLocked.get()) {
                return LOCKED;
            }
            if (!keyguardShowing.get()) {
                return ALLOWED;
            }
            // Some first boots report a keyguard until the next sleep and wake, with no
            // screen to dismiss. TrustManager cannot confirm a nonsecure keyguard. On an
            // image that disables swipe, even a shell-forced one can look like that stale bit.
            return swipeDisabled.get() && !keyguardSecure.get() ? ALLOWED : LOCKED;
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
