package org.local.emulatte.guest;

import android.content.Context;

final class GuestApplication {
    static Runnable onCheck = () -> {};
    static boolean sharingAllowed(Context context) {
        onCheck.run();
        return true;
    }
}
