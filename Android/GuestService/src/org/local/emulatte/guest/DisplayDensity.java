package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.os.RemoteException;
import android.util.DisplayMetrics;
import android.view.Display;
import android.view.DisplayAddress;
import android.view.WindowManagerGlobal;

/** Apply the host's density only to the secondary display it observed. */
final class DisplayDensity {
    private DisplayDensity() {}

    static void set(Context context, long id, long port, long density) throws RequestException {
        if (id <= Display.DEFAULT_DISPLAY || id > Integer.MAX_VALUE || port <= 0) {
            throw new RequestException("expected a secondary display and port");
        }
        // Use the same minimum as wm density and the highest standard Android density.
        if (density < 72 || density > DisplayMetrics.DENSITY_XXXHIGH) {
            throw new RequestException("density must be between 72 and 640 dpi");
        }
        Display display = context.getSystemService(DisplayManager.class).getDisplay((int) id);
        DisplayAddress address = display == null ? null : display.getAddress();
        if (address == null || address.getPort() != port) {
            throw new RequestException("display is no longer available on that port");
        }
        try {
            WindowManagerGlobal.getWindowManagerService().setForcedDisplayDensityForUser(
                    (int) id, (int) density, context.getUserId());
        } catch (RemoteException | SecurityException e) {
            throw new RequestException("Android refused the display density");
        }
    }
}
