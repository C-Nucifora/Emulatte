package org.local.emulatte.guest;

import android.content.Context;
import android.location.LocationManager;
import android.os.Process;

/** Changes the user setting. Provider caches update separately. */
final class LocationSwitch {
    private final LocationManager mLocation;

    LocationSwitch(Context context) {
        mLocation = context.getSystemService(LocationManager.class);
    }

    void set(Object enabled) throws RequestException {
        boolean requested = ManageRules.requireBoolean(enabled, "enabled");
        mLocation.setLocationEnabledForUser(requested, Process.myUserHandle());
        // SystemSettingsHelper ignores a rejected settings write.
        ManageRules.checkLocation(requested, mLocation.isLocationEnabled());
    }
}
