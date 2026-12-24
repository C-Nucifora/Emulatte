package org.local.emulatte.guest;

import android.content.Context;
import android.location.LocationManager;
import android.os.Process;

/** Android's own location setting, which the Mac turns off so that no app gets a fix. */
final class LocationSwitch {
    private final LocationManager mLocation;

    LocationSwitch(Context context) {
        mLocation = context.getSystemService(LocationManager.class);
    }

    void set(Object enabled) throws RequestException {
        mLocation.setLocationEnabledForUser(
                ManageRules.requireBoolean(enabled, "enabled"), Process.myUserHandle());
    }
}
