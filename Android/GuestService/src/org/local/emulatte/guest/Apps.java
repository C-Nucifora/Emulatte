package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.app.KeyguardManager;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.os.UserManager;
import android.util.Base64;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.util.List;

/** Lists and launches activities that appear in the launcher. */
final class Apps {
    private static final int ICON_PIXELS = 192;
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
            apps.put(new JSONObject()
                    .put("package", info.activityInfo.packageName)
                    .put("activity", info.activityInfo.name)
                    .put("label", info.loadLabel(mPackageManager).toString()));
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

    void icon(String packageName, JSONObject reply) throws RequestException, JSONException {
        if (launcherActivities(packageName).isEmpty()) {
            throw new RequestException(packageName + " has no launcher activity");
        }
        Drawable icon;
        try {
            icon = mPackageManager.getApplicationIcon(packageName);
        } catch (PackageManager.NameNotFoundException e) {
            throw new RequestException(packageName + " is not installed");
        }

        Bitmap bitmap = Bitmap.createBitmap(ICON_PIXELS, ICON_PIXELS, Bitmap.Config.ARGB_8888);
        icon.setBounds(0, 0, ICON_PIXELS, ICON_PIXELS);
        icon.draw(new Canvas(bitmap));
        ByteArrayOutputStream png = new ByteArrayOutputStream();
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, png);
        bitmap.recycle();
        reply.put("png", Base64.encodeToString(png.toByteArray(), Base64.NO_WRAP));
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
