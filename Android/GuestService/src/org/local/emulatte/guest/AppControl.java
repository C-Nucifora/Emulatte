package org.local.emulatte.guest;

import android.app.ActivityManager;
import android.content.Context;
import android.content.pm.ApplicationInfo;

/** Force-stops apps. Android asks the user nothing. */
final class AppControl {
    private AppControl() {}

    static void stop(Context context, String name) throws RequestException {
        String packageName = ManageRules.packageName(name);
        AppPackages.requireUnlocked(context);
        boolean persistent = (AppPackages.require(context, packageName).flags
                & ApplicationInfo.FLAG_PERSISTENT) != 0;
        ManageRules.refuseStop(packageName, context.getPackageName(), persistent);
        context.getSystemService(ActivityManager.class).forceStopPackage(packageName);
        // Android ignores a protected package without an error, and leaves it unstopped.
        if ((AppPackages.require(context, packageName).flags & ApplicationInfo.FLAG_STOPPED) == 0) {
            throw new RequestException(
                    "Android did not leave " + packageName + " stopped", ManageRules.REFUSED);
        }
    }
}
