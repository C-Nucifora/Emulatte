package org.local.emulatte.guest;

import android.content.Context;

final class GuestApplication {
    static Runnable onCheck = () -> {};
    static boolean locked;
    static boolean lockScreenAsksForCredential(Context context) { return locked; }
    static boolean sharingAllowed(Context context) {
        onCheck.run();
        return !locked;
    }
    static SharingState sharingState(Context context) {
        return locked ? SharingState.LOCKED : SharingState.ALLOWED;
    }
}
