package org.local.emulatte.guest;

import android.app.Application;
import android.app.KeyguardManager;
import android.content.Context;
import android.os.UserManager;

public final class GuestApplication extends Application {
    @Override
    public void onCreate() {
        super.onCreate();
        // User 0 owns the player session. Other profiles must not race it for
        // the host's vsock port or receive the primary user's requests.
        if (!getSystemService(UserManager.class).isSystemUser()) {
            return;
        }
        new Thread(new VsockServer(new RequestHandler(this)), "vsock-listener").start();
        new Thread(new VirtualWifi(this), "virtual-wifi").start();
    }

    static boolean sharingAllowed(Context context) {
        try {
            UserManager users = context.getSystemService(UserManager.class);
            KeyguardManager keyguard = context.getSystemService(KeyguardManager.class);
            return users.isSystemUser() && users.isUserForeground() && users.isUserUnlocked()
                    && !keyguard.isDeviceLocked() && !keyguard.isKeyguardLocked();
        } catch (RuntimeException ignored) {
            return false;
        }
    }
}
