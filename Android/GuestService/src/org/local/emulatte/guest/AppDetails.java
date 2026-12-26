package org.local.emulatte.guest;

import android.Manifest;
import android.app.LocaleConfig;
import android.app.usage.StorageStats;
import android.app.usage.StorageStatsManager;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.LocaleList;
import android.os.Process;
import android.util.FeatureFlagUtils;
import android.util.JsonWriter;

import java.io.IOException;
import java.util.Objects;

/** What Android knows about one installed app, including how much space it uses. */
final class AppDetails {
    private AppDetails() {}

    static void info(Context context, Apps apps, String name, JsonWriter json)
            throws RequestException, IOException {
        String packageName = Arguments.packageName(name);
        PackageManager packages = context.getPackageManager();
        PackageInfo info;
        try {
            info = packages.getPackageInfo(packageName,
                    PackageManager.PackageInfoFlags.of(PackageManager.GET_PERMISSIONS));
        } catch (PackageManager.NameNotFoundException e) {
            throw AppPackages.notInstalled(packageName);
        }
        ApplicationInfo app = info.applicationInfo;

        json.name("label").value(app.loadLabel(packages).toString())
                .name("versionName").value(Objects.toString(info.versionName, ""))
                .name("versionCode").value(info.getLongVersionCode())
                .name("installed").value(info.firstInstallTime)
                .name("updated").value(info.lastUpdateTime)
                .name("targetSdk").value(app.targetSdkVersion)
                .name("minSdk").value(app.minSdkVersion)
                .name("system").value(AppPackages.isSystem(app))
                .name("enabled").value(app.enabled);

        var activities = apps.launcherActivities(packageName);
        json.name("languageSettings").value(!activities.isEmpty() && offersLanguages(context, app));
        json.name("activities").beginArray();
        for (ResolveInfo activity : activities) {
            json.beginObject()
                    .name("activity").value(activity.activityInfo.name)
                    .name("label").value(activity.loadLabel(packages).toString())
                    .endObject();
        }
        json.endArray();

        json.name("permissions").beginArray();
        if (info.requestedPermissions != null) {
            for (int i = 0; i < info.requestedPermissions.length; i++) {
                boolean granted = (info.requestedPermissionsFlags[i]
                        & PackageInfo.REQUESTED_PERMISSION_GRANTED) != 0;
                json.beginObject()
                        .name("name").value(info.requestedPermissions[i])
                        .name("granted").value(granted)
                        .endObject();
            }
        }
        json.endArray();
        storage(context, app, json);
    }

    // Follow Android 17 Settings' AppLocaleUtil. The stock image has no disallowed packages.
    private static boolean offersLanguages(Context context, ApplicationInfo app) {
        if (app.isSignedWithPlatformKey()) {
            return false;
        }
        try {
            Context target = context.createPackageContext(app.packageName, 0);
            LocaleConfig config;
            try {
                config = new LocaleConfig(target);
            } catch (SecurityException denied) {
                // Other installers' runtime overrides can require READ_APP_SPECIFIC_LOCALES.
                config = LocaleConfig.fromContextIgnoringOverride(target);
            }
            LocaleList locales = config.getStatus() == LocaleConfig.STATUS_SUCCESS
                    ? config.getSupportedLocales() : null;
            if (locales != null) {
                return !locales.isEmpty();
            }
            return !FeatureFlagUtils.isEnabled(context,
                    FeatureFlagUtils.SETTINGS_APP_LOCALE_OPT_IN_ENABLED)
                    && target.getAssets().getNonSystemLocales().length > 0;
        } catch (PackageManager.NameNotFoundException | RuntimeException e) {
            // Missing or malformed resources must not hide the rest of App Info.
            return false;
        }
    }

    private static void storage(Context context, ApplicationInfo app, JsonWriter json)
            throws RequestException, IOException {
        if (context.checkSelfPermission(Manifest.permission.PACKAGE_USAGE_STATS)
                != PackageManager.PERMISSION_GRANTED) {
            return;
        }
        StorageStats stats;
        try {
            stats = context.getSystemService(StorageStatsManager.class).queryStatsForPackage(
                    app.storageUuid, app.packageName, Process.myUserHandle());
        } catch (PackageManager.NameNotFoundException e) {
            throw AppPackages.notInstalled(app.packageName);
        } catch (SecurityException e) {
            // Usage access can be switched off even for a holder of the permission.
            return;
        }
        json.name("storage").beginObject()
                .name("appBytes").value(stats.getAppBytes())
                .name("dataBytes").value(stats.getDataBytes())
                .name("cacheBytes").value(stats.getCacheBytes())
                .endObject();
    }
}
