package org.local.emulatte.guest;

import android.content.Context;
import android.hardware.display.DisplayManager;
import android.view.Display;
import android.view.DisplayAddress;
import android.view.DisplayInfo;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.concurrent.Executor;

/** Enabled displays that are attached to a physical port. */
final class Displays implements DisplayManager.DisplayListener, AutoCloseable {
    private final DisplayManager mDisplayManager;
    private final GuestAccess mAccess;
    private final int mId;
    private volatile boolean mEnded;
    // Closing a socket leaves queued edits and composition cleanup for the IME.
    private boolean mClosed;
    private Runnable mDisconnect;

    Displays(Context context) {
        this(context.getSystemService(DisplayManager.class), GuestAccess.MANAGER, Display.INVALID_DISPLAY);
    }

    private Displays(DisplayManager manager, GuestAccess access, int id) {
        mDisplayManager = manager;
        mAccess = access;
        mId = id;
    }

    /** Bind as soon as the engine supplies its byte, before waiting for client data. */
    Displays forAccess(GuestAccess access) throws RequestException {
        if (access == GuestAccess.MANAGER) {
            return this;
        }
        for (Display display : mDisplayManager.getDisplays()) {
            DisplayInfo info = new DisplayInfo();
            if (display.getDisplayInfo(info) && info.address != null
                    && access.includes(info.address.getPort())) {
                return new Displays(mDisplayManager, access, display.getDisplayId());
            }
        }
        throw GuestAccess.denied();
    }

    void monitor(Executor executor, Runnable disconnect) throws RequestException {
        if (mAccess == GuestAccess.MANAGER) {
            return;
        }
        mDisconnect = disconnect;
        mDisplayManager.registerDisplayListener(executor,
                DisplayManager.EVENT_TYPE_DISPLAY_REMOVED | DisplayManager.EVENT_TYPE_DISPLAY_CHANGED,
                this);
        // Removal can race registration.
        if (!active()) {
            throw GuestAccess.denied();
        }
    }

    @Override public void onDisplayAdded(int id) {}

    @Override public void onDisplayChanged(int id) {
        if (id == mId && !active()) {
            onDisplayRemoved(id);
        }
    }

    @Override public synchronized void onDisplayRemoved(int id) {
        if (id == mId && !mEnded && !mClosed) {
            mEnded = true;
            mDisconnect.run();
        }
    }

    @Override public void close() {
        if (mDisconnect != null) {
            synchronized (this) {
                mClosed = true;
            }
            try {
                mDisplayManager.unregisterDisplayListener(this);
            } catch (RuntimeException ignored) {
                // Already ended. A late callback cannot touch the socket.
            }
        }
    }

    boolean active() {
        try {
            return mAccess == GuestAccess.MANAGER || stillAllowed(mId);
        } catch (RuntimeException ignored) {
            // A failing display lookup also ends the lease on the input method's main thread.
            return false;
        }
    }

    boolean owns(long id) {
        return mAccess == GuestAccess.MANAGER || (!mEnded && mId == id);
    }

    /** A lookup or a stream write can wait across a display change. */
    boolean stillAllowed(long id) {
        return enabledPort(id) != DisplayAddress.INVALID_PORT;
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
            if (!owns(display.getDisplayId()) || port == DisplayAddress.INVALID_PORT
                    || !mAccess.includes(port)) {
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
        if (stillAllowed(id)) {
            return (int) id;
        }
        throw new RequestException("display " + id + " is not an available physical display");
    }

    int enabledPort(long id) {
        if (!owns(id)) {
            return DisplayAddress.INVALID_PORT;
        }
        // getDisplay(id) can still find a disabled panel. Use the same set as list().
        for (Display display : mDisplayManager.getDisplays()) {
            if (display.getDisplayId() == id) {
                DisplayInfo info = new DisplayInfo();
                if (display.getDisplayInfo(info) && info.address != null) {
                    int port = info.address.getPort();
                    return mAccess.includes(port) ? port : DisplayAddress.INVALID_PORT;
                }
            }
        }
        return DisplayAddress.INVALID_PORT;
    }
}
