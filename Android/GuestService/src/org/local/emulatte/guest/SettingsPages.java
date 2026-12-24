package org.local.emulatte.guest;

import android.app.ActivityOptions;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.provider.Settings;

/**
 * Opens pages of Android's settings app on a display, for the user to act in. A reply only means that
 * Android accepted the page, not that the user did anything there.
 */
final class SettingsPages {
    private static final String SETTINGS_PACKAGE = "com.android.settings";
    /** Settings declares this for its own storage page. The SDK has no constant for it. */
    private static final String ACTION_APP_STORAGE = "com.android.settings.APP_STORAGE_SETTINGS";

    private final Context mContext;
    private final Displays mDisplays;

    SettingsPages(Context context, Displays displays) {
        mContext = context;
        mDisplays = displays;
    }

    /** Android's own details page for one app. */
    void openApp(String name, long display) throws RequestException {
        open(appPage(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, name), display);
    }

    /**
     * The app's storage page, which has Android's Clear storage and Clear cache buttons. Clearing
     * directly needs CLEAR_APP_USER_DATA or INTERNAL_DELETE_CACHE_FILES, which would skip the user.
     */
    void openStorage(String name, long display) throws RequestException {
        ManageRules.refuseOwnPackage(name, mContext.getPackageName(), "cleared");
        open(appPage(ACTION_APP_STORAGE, name), display);
    }

    /** One of the general pages in {@link ManageRules#settingsAction}. */
    void openPage(String page, long display) throws RequestException {
        String action = ManageRules.settingsAction(page);
        AppPackages.requireUnlocked(mContext);
        open(new Intent(action), display);
    }

    private Intent appPage(String action, String name) throws RequestException {
        String packageName = ManageRules.packageName(name);
        AppPackages.requireUnlocked(mContext);
        AppPackages.require(mContext, packageName);
        return new Intent(action, Uri.fromParts("package", packageName, null));
    }

    private void open(Intent page, long display) throws RequestException {
        int displayId = mDisplays.require(display);
        // Other apps may declare the same actions. A new task keeps each request on its own display
        // instead of bringing an older settings task to the front.
        page.setPackage(SETTINGS_PACKAGE)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK);
        ActivityOptions options = ActivityOptions.makeBasic().setLaunchDisplayId(displayId);
        AppPackages.requireUnlocked(mContext);
        try {
            mContext.startActivity(page, options.toBundle());
        } catch (ActivityNotFoundException | SecurityException e) {
            throw new RequestException("Android could not open that settings page");
        }
    }
}
