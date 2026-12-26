package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.view.Display;
import android.view.DisplayAddress;
import android.view.DisplayInfo;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Enabled displays that are attached to a physical port. */
final class Displays {
    private final DisplayManager mDisplayManager;
    private final GuestAccess mAccess;

    Displays(Context context) {
        this(context.getSystemService(DisplayManager.class), GuestAccess.MANAGER);
    }

    private Displays(DisplayManager manager, GuestAccess access) {
        mDisplayManager = manager;
        mAccess = access;
    }

    Displays forAccess(GuestAccess access) {
        return access == GuestAccess.MANAGER ? this : new Displays(mDisplayManager, access);
    }

    /** A lookup or a stream write can wait across a display change. */
    boolean stillAllowed(long id) {
        return mAccess == GuestAccess.MANAGER || mAccess.includes(enabledPort(id));
    }

    void list(JSONObject reply) throws JSONException {
        JSONArray displays = new JSONArray();
        for (Display display : mDisplayManager.getDisplays()) {
            // Read the mode and rotation from the same display update.
            DisplayInfo info = new DisplayInfo();
            if (!display.getDisplayInfo(info) || info.address == null) {
                continue;
            }
            int port = info.address.getPort();
            if (port == DisplayAddress.INVALID_PORT || !mAccess.includes(port)) {
                continue;
            }
            // The mode size is the panel's own pixel size, which does not change with rotation.
            Display.Mode mode = info.getMode();
            displays.put(new JSONObject()
                    .put("id", display.getDisplayId())
                    .put("uniqueID", java.util.Objects.toString(info.uniqueId, ""))
                    .put("width", mode.getPhysicalWidth())
                    .put("height", mode.getPhysicalHeight())
                    .put("port", port)
                    .put("rotation", info.rotation * 90)
                    .put("density", info.logicalDensityDpi));
        }
        reply.put("displays", displays);
    }

    /** Returns the display ID if it names a display that {@link #list} would report. */
    int require(long id) throws RequestException {
        int port = enabledPort(id);
        if (port != DisplayAddress.INVALID_PORT && mAccess.includes(port)) {
            return (int) id;
        }
        throw new RequestException("display " + id + " is not an available physical display");
    }

    int enabledPort(long id) {
        // getDisplay(id) can still find a disabled panel. Use the same set as list().
        for (Display display : mDisplayManager.getDisplays()) {
            if (display.getDisplayId() == id) {
                DisplayInfo info = new DisplayInfo();
                if (display.getDisplayInfo(info) && info.address != null) {
                    return info.address.getPort();
                }
            }
        }
        return DisplayAddress.INVALID_PORT;
    }
}
