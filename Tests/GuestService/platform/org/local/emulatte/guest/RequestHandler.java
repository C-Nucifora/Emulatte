package org.local.emulatte.guest;

import org.json.JSONObject;

final class RequestHandler {
    long connectionOrder;
    static final int VERSION = 1;
    final android.content.Context context = new android.content.Context();
    boolean remove;
    boolean handled;
    long timeout;

    Displays displays(GuestAccess access) throws RequestException {
        return new Displays(context).forAccess(access);
    }

    void monitor(Displays displays, Runnable disconnect) throws RequestException {
        displays.monitor(Runnable::run, disconnect);
    }

    boolean handle(GuestAccess access, Displays displays, String frame, java.io.FileInputStream in,
            java.io.OutputStream out, JSONObject reply, long order) {
        timeout = android.system.Os.timeout;
        connectionOrder = order;
        handled = displays.active() && frame.equals("{}");
        if (remove) context.displays.listener.onDisplayRemoved(7);
        return false;
    }

    static String requireString(JSONObject request, String field) {
        return (String) request.opt(field);
    }
    static long requireInteger(JSONObject request, String field) {
        return ((Number) request.opt(field)).longValue();
    }
}
