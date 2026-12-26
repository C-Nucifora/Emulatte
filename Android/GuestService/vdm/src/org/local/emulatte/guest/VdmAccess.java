package org.local.emulatte.guest;

/** Check for a lock before checking whether the display is awake. */
final class VdmAccess {
    private VdmAccess() {}

    static String refusal(SharingState sharing, SharingState.Query awake) {
        if (sharing == SharingState.LOCKED) return "locked";
        if (sharing != SharingState.ALLOWED) return "unavailable";
        try {
            return awake.get() ? null : "display asleep";
        } catch (Exception ignored) {
            return "unavailable";
        }
    }
}
