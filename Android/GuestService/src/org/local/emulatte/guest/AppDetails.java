package org.local.emulatte.guest;

import android.Manifest;
import android.app.usage.StorageStats;
import android.app.usage.StorageStatsManager;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Process;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.IOException;
import java.util.Objects;

/** What Android knows about one installed app, including how much space it uses. */
final class AppDetails {
    private AppDetails() {}

    static void info(Context context, Apps apps, String name, JSONObject reply)
            throws RequestException, JSONException, IOException {
        String packageName = ManageRules.packageName(name);
        PackageManager packages = context.getPackageManager();
        PackageInfo info;
        try {
            info = packages.getPackageInfo(packageName,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_PERMISSIONS));
        } catch (PackageManager.NameNotFoundException e) {
            throw AppPackages.notInstalled(packageName);
        }
        ApplicationInfo app = info.applicationInfo;

        JSONArray activities = new JSONArray();
        for (ResolveInfo activity : apps.launcherActivities(packageName)) {
            activities.put(new JSONObject()
                    .put("activity", activity.activityInfo.name)
                    .put("label", activity.loadLabel(packages).toString()));
        }

        JSONArray permissions = new JSONArray();
        if (info.requestedPermissions != null) {
            for (int i = 0; i < info.requestedPermissions.length; i++) {
                boolean granted = (info.requestedPermissionsFlags[i]
                        & PackageInfo.REQUESTED_PERMISSION_GRANTED) != 0;
                permissions.put(new JSONObject()
                        .put("name", info.requestedPermissions[i])
                        .put("granted", granted));
            }
        }

        reply.put("label", app.loadLabel(packages).toString())
                .put("versionName", Objects.toString(info.versionName, ""))
                .put("versionCode", info.getLongVersionCode())
                .put("installed", info.firstInstallTime)
                .put("updated", info.lastUpdateTime)
                .put("targetSdk", app.targetSdkVersion)
                .put("minSdk", app.minSdkVersion)
                .put("system", AppPackages.isSystem(app))
                .put("enabled", app.enabled)
                .put("activities", activities)
                .put("permissions", permissions);
        JSONObject storage = storage(context, app);
        if (storage != null) {
            reply.put("storage", storage);
        }
    }

    /**
     * The space one app uses, or null if the service may not ask. Android gives these figures only
     * to holders of PACKAGE_USAGE_STATS.
     */
    private static JSONObject storage(Context context, ApplicationInfo app)
            throws RequestException, JSONException, IOException {
        if (context.checkSelfPermission(Manifest.permission.PACKAGE_USAGE_STATS)
                != PackageManager.PERMISSION_GRANTED) {
            return null;
        }
        StorageStats stats;
        try {
            stats = context.getSystemService(StorageStatsManager.class).queryStatsForPackage(
                    app.storageUuid, app.packageName, Process.myUserHandle());
        } catch (PackageManager.NameNotFoundException e) {
            throw AppPackages.notInstalled(app.packageName);
        } catch (SecurityException e) {
            // Usage access can be switched off even for a holder of the permission.
            return null;
        }
        return new JSONObject()
                .put("appBytes", stats.getAppBytes())
                .put("dataBytes", stats.getDataBytes())
                .put("cacheBytes", stats.getCacheBytes());
    }
}
