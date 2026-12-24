package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.app.KeyguardManager;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.drawable.AdaptiveIconDrawable;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.os.UserManager;
import android.util.Base64;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.util.List;
import java.util.Objects;

/** Lists and launches activities that appear in the launcher. */
final class Apps {
    private static final String UNLOCK_REQUIRED = "Unlock Android System to launch apps.";

    private final Context mContext;
    private final PackageManager mPackageManager;
    private final Displays mDisplays;

    Apps(Context context, Displays displays) {
        mContext = context;
        mPackageManager = context.getPackageManager();
        mDisplays = displays;
    }

    void list(JSONObject reply) throws JSONException {
        JSONArray apps = new JSONArray();
        for (ResolveInfo info : launcherActivities(null)) {
            String packageName = info.activityInfo.packageName;
            PackageInfo version;
            try {
                version = mPackageManager.getPackageInfo(
                        packageName, PackageManager.PackageInfoFlags.of(0));
            } catch (PackageManager.NameNotFoundException e) {
                continue; // Uninstalled since the query.
            }
            apps.put(new JSONObject()
                    .put("package", packageName)
                    .put("activity", info.activityInfo.name)
                    .put("label", info.loadLabel(mPackageManager).toString())
                    .put("category", info.activityInfo.applicationInfo.category)
                    .put("versionName", Objects.toString(version.versionName, ""))
                    .put("versionCode", version.getLongVersionCode()));
        }
        reply.put("sdk", Build.VERSION.SDK_INT).put("apps", apps);
    }

    void launch(String packageName, String activity, long display) throws RequestException {
        requireUnlocked();
        int displayId = mDisplays.require(display);
        boolean launchable = launcherActivities(packageName).stream()
                .anyMatch(info -> info.activityInfo.name.equals(activity));
        if (!launchable) {
            throw new RequestException(
                    packageName + "/" + activity + " is not a launcher activity");
        }

        Intent intent = launcherIntent()
                .setClassName(packageName, activity)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK
                        | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
        ActivityOptions options = ActivityOptions.makeBasic().setLaunchDisplayId(displayId);
        // Android may have locked during the display and activity lookups.
        requireUnlocked();
        try {
            mContext.startActivity(intent, options.toBundle());
        } catch (ActivityNotFoundException | SecurityException e) {
            throw new RequestException("launch refused: " + e.getMessage());
        }
    }

    private void requireUnlocked() throws RequestException {
        // Match GuestApplication.sharingAllowed, but distinguish a confirmed screen lock.
        try {
            UserManager users = mContext.getSystemService(UserManager.class);
            KeyguardManager keyguard = mContext.getSystemService(KeyguardManager.class);
            if (!users.isSystemUser() || !users.isUserForeground() || !users.isUserUnlocked()) {
                throw new RequestException(UNLOCK_REQUIRED);
            }
            if (keyguard.isDeviceLocked() || keyguard.isKeyguardLocked()) {
                throw new RequestException(UNLOCK_REQUIRED, "locked");
            }
        } catch (RuntimeException ignored) {
            throw new RequestException(UNLOCK_REQUIRED);
        }
    }

    /** Takes the request's raw size value, or null for the default. */
    void icon(String packageName, Object size, JSONObject reply)
            throws RequestException, JSONException {
        int pixels = Arguments.iconPixels(size);
        if (launcherActivities(packageName).isEmpty()) {
            throw new RequestException(packageName + " has no launcher activity");
        }
        Drawable icon;
        try {
            icon = mPackageManager.getApplicationIcon(packageName);
        } catch (PackageManager.NameNotFoundException e) {
            throw new RequestException(packageName + " is not installed");
        }

        ByteArrayOutputStream png = new ByteArrayOutputStream();
        Bitmap bitmap = Bitmap.createBitmap(pixels, pixels, Bitmap.Config.ARGB_8888);
        try {
            Canvas canvas = new Canvas(bitmap);
            if (icon instanceof AdaptiveIconDrawable adaptive) {
                drawUnmasked(adaptive, pixels, canvas);
            } else {
                icon.setBounds(0, 0, pixels, pixels);
                icon.draw(canvas);
            }
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, png);
        } finally {
            bitmap.recycle();
        }
        reply.put("png", Base64.encodeToString(png.toByteArray(), Base64.NO_WRAP))
                .put("adaptive", icon instanceof AdaptiveIconDrawable);
    }

    /**
     * Fills the square with the part of the layers that a launcher mask is cut from, at the same
     * scale as a masked icon. Setting bounds on the icon itself would allocate a second bitmap.
     */
    private static void drawUnmasked(AdaptiveIconDrawable icon, int pixels, Canvas canvas) {
        canvas.drawColor(Color.BLACK); // AdaptiveIconDrawable puts black behind its layers too.
        int inset = Math.round(pixels * AdaptiveIconDrawable.getExtraInsetFraction());
        for (Drawable layer : new Drawable[] {icon.getBackground(), icon.getForeground()}) {
            if (layer != null) {
                layer.setBounds(-inset, -inset, pixels + inset, pixels + inset);
                layer.draw(canvas);
            }
        }
    }

    /** Pass null for every package. Activities that are not exported cannot be launched by us. */
    private List<ResolveInfo> launcherActivities(String packageName) {
        return mPackageManager.queryIntentActivities(launcherIntent().setPackage(packageName),
                        PackageManager.ResolveInfoFlags.of(0)).stream()
                .filter(info -> info.activityInfo.exported)
                .toList();
    }

    private static Intent launcherIntent() {
        return new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER);
    }
}
