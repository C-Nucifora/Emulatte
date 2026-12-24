package org.local.emulatte.guest;

import android.app.admin.DevicePolicyManager;
import android.app.trust.ITrustManager;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.ServiceManager;
import android.os.UserManager;
import android.view.WindowManagerGlobal;

/** Android lookups shared by the operations that manage apps. */
final class AppPackages {
    private AppPackages() {}

    /**
     * Returns the installed app. Android hides some packages from the service, mainly apps without a
     * launcher activity that it did not install. Those count as not installed.
     */
    static ApplicationInfo require(Context context, String name) throws RequestException {
        try {
            return context.getPackageManager().getApplicationInfo(
                    name, PackageManager.ApplicationInfoFlags.of(0));
        } catch (PackageManager.NameNotFoundException e) {
            throw notInstalled(name);
        }
    }

    static RequestException notInstalled(String name) {
        return new RequestException(name + " is not installed", "not_installed");
    }

    static boolean isSystem(ApplicationInfo app) {
        return (app.flags
                & (ApplicationInfo.FLAG_SYSTEM | ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0;
    }

    static void refuseAdmin(Context context, String packageName) throws RequestException {
        DevicePolicyManager policy = context.getSystemService(DevicePolicyManager.class);
        ManageRules.refuseAdmin(packageName, policy != null && policy.packageHasActiveAdmins(packageName));
    }

    /** Checks the packages this service can see, mainly those with a launcher activity. */
    static void refuseSharedStorage(Context context, String packageName) throws RequestException {
        ManageRules.refuseSharedStorage(packageName, context.getPackageManager()
                .getInstalledPackages(PackageManager.PackageInfoFlags.of(0)).stream()
                .map(info -> info.packageName).toList());
    }

    static void requireUnlocked(Context context) throws RequestException {
        // KeyguardManager returns false for both lock queries on Binder failure.
        ManageRules.requireUnlocked(() -> {
            UserManager users = context.getSystemService(UserManager.class);
            return users.isSystemUser() && users.isUserForeground() && users.isUserUnlocked();
        }, () -> ITrustManager.Stub.asInterface(ServiceManager.getServiceOrThrow(Context.TRUST_SERVICE))
                .isDeviceLocked(context.getUserId(), context.getDeviceId()),
                () -> WindowManagerGlobal.getWindowManagerService().isKeyguardLocked());
    }
}
