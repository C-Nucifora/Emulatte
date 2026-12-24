package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.view.Display;
import android.view.DisplayAddress;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Enabled displays that are attached to a physical port. */
final class Displays {
    private final DisplayManager mDisplayManager;

    Displays(Context context) {
        mDisplayManager = context.getSystemService(DisplayManager.class);
    }

    void list(JSONObject reply) throws JSONException {
        JSONArray displays = new JSONArray();
        for (Display display : mDisplayManager.getDisplays()) {
            int port = physicalPort(display);
            if (port == DisplayAddress.INVALID_PORT) {
                continue;
            }
            // The mode size is the panel's own pixel size, which does not change with rotation.
            Display.Mode mode = display.getMode();
            displays.put(new JSONObject()
                    .put("id", display.getDisplayId())
                    .put("uniqueID", java.util.Objects.toString(display.getUniqueId(), ""))
                    .put("width", mode.getPhysicalWidth())
                    .put("height", mode.getPhysicalHeight())
                    .put("port", port));
        }
        reply.put("displays", displays);
    }

    /** Returns the display ID if it names a display that {@link #list} would report. */
    int require(long id) throws RequestException {
        if (id >= 0 && id <= Integer.MAX_VALUE) {
            Display display = mDisplayManager.getDisplay((int) id);
            if (display != null && physicalPort(display) != DisplayAddress.INVALID_PORT) {
                return (int) id;
            }
        }
        throw new RequestException("display " + id + " is not an available physical display");
    }

    private static int physicalPort(Display display) {
        DisplayAddress address = display.getAddress();
        return address == null ? DisplayAddress.INVALID_PORT : address.getPort();
    }
}
