package org.local.emulatte.guest;

/** Only a confirmed credential lock should make the host ask for an unlock. */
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
