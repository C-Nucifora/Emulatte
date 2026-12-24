package org.local.emulatte.guest;

import android.content.Context;
import android.os.RemoteException;
import android.view.WindowManagerGlobal;

/** Apply the host's density only to the secondary display it observed. */
final class DisplayDensity {
    private DisplayDensity() {}

    static void set(Context context, Displays displays, long id, long port, long density)
            throws RequestException {
        int dpi = Arguments.density(id, port, density, displays.enabledPort(id));
        try {
            WindowManagerGlobal.getWindowManagerService().setForcedDisplayDensityForUser(
                    (int) id, dpi, context.getUserId());
        } catch (RemoteException | SecurityException e) {
            throw new RequestException("Android refused the display density");
        }
        // WindowManager silently returns if the panel disappeared before the call.
        if (displays.enabledPort(id) != port) {
            throw new RequestException("display is no longer available on that port");
        }
    }
}
