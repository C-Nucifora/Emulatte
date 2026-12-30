package org.local.emulatte.guest;

import android.app.Application;
import android.app.trust.ITrustManager;
import android.content.Context;
import android.content.res.Resources;
import android.os.ServiceManager;
import android.os.UserManager;
import android.view.WindowManagerGlobal;

public final class GuestApplication extends Application {
    @Override
    public void onCreate() {
        super.onCreate();
        // User 0 owns the player session. Other profiles must not race it for
        // the host's vsock port or receive the primary user's requests.
        if (!getSystemService(UserManager.class).isSystemUser()) {
            return;
        }
        ExportGrantService.stop(this);
        A11ySession.recover(this);
        RequestHandler handler = new RequestHandler(this);
        new Thread(() -> {
            // This can end the process, so it comes before the Mac can connect.
            Obb.awaitAccess(this);
            new Thread(new VsockServer(handler, GuestAccess.WINDOW_PORT),
                    "window-vsock-listener").start();
            new VsockServer(handler, GuestAccess.MANAGER_PORT).run();
        }, "vsock-listener").start();
        new Thread(new VirtualWifi(this), "virtual-wifi").start();
    }

    static boolean sharingAllowed(Context context) {
        return sharingState(context) == SharingState.ALLOWED;
    }

    /**
     * Whether the lock screen shows and wants a password, PIN or pattern, or a SIM card's PIN.
     * A failed query counts as yes, because a password that is not known to be one is typed in
     * the open.
     */
    static boolean lockScreenAsksForCredential(Context context) {
        try {
            return WindowManagerGlobal.getWindowManagerService().isKeyguardLocked()
                    && WindowManagerGlobal.getWindowManagerService()
                            .isKeyguardSecure(context.getUserId());
        } catch (Exception e) {
            return true;
        }
    }

    static SharingState sharingState(Context context) {
        // KeyguardManager turns Binder failures into false for all three lock queries.
        // Ask the same services directly so a failed check denies access.
        return SharingState.check(() -> {
            UserManager users = context.getSystemService(UserManager.class);
            return users.isSystemUser() && users.isUserForeground() && users.isUserUnlocked();
        }, () -> ITrustManager.Stub.asInterface(
                ServiceManager.getServiceOrThrow(Context.TRUST_SERVICE))
                .isDeviceLocked(context.getUserId(), context.getDeviceId()),
                () -> WindowManagerGlobal.getWindowManagerService().isKeyguardLocked(),
                () -> {
                    Resources resources = context.getResources();
                    int id = resources.getIdentifier("config_disableLockscreenByDefault",
                            "bool", "android");
                    return resources.getBoolean(id); // A missing resource throws and denies access.
                },
                () -> WindowManagerGlobal.getWindowManagerService()
                        .isKeyguardSecure(context.getUserId()));
    }
}
