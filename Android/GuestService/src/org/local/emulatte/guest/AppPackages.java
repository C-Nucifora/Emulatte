package org.local.emulatte.guest;

import android.app.KeyguardManager;
import android.app.admin.DevicePolicyManager;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.UserManager;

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

    /** The same test as for launching an app. A failed query denies. */
    static void requireUnlocked(Context context) throws RequestException {
        String message = "Unlock Android to manage apps.";
        try {
            UserManager users = context.getSystemService(UserManager.class);
            KeyguardManager keyguard = context.getSystemService(KeyguardManager.class);
            if (!users.isSystemUser() || !users.isUserForeground() || !users.isUserUnlocked()) {
                throw new RequestException(message);
            }
            if (keyguard.isDeviceLocked() || keyguard.isKeyguardLocked()) {
                throw new RequestException(message, "locked");
            }
        } catch (RuntimeException ignored) {
            throw new RequestException(message);
        }
    }
}
