package org.local.emulatte.guest;

import org.json.JSONObject;

final class RequestHandler {
    static String requireString(JSONObject request, String field) {
        return (String) request.opt(field);
    }
    static long requireInteger(JSONObject request, String field) {
        return (Integer) request.opt(field);
    }
}
