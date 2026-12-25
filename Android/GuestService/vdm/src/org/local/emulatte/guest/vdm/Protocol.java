package org.local.emulatte.guest.vdm;

import org.json.JSONException;
import org.json.JSONObject;

final class Protocol {
    private Protocol() {}

    static String string(JSONObject message, String field) {
        if (message.opt(field) instanceof String value && !value.isEmpty()) {
            return value;
        }
        throw new IllegalArgumentException("missing string " + field);
    }

    static long number(JSONObject message, String field) {
        Object value = message.opt(field);
        if (value instanceof Integer || value instanceof Long) {
            return ((Number) value).longValue();
        }
        throw new IllegalArgumentException("missing integer " + field);
    }

    static int integer(JSONObject message, String field) {
        return Math.toIntExact(number(message, field));
    }

    static Geometry geometry(JSONObject message) {
        return new Geometry(integer(message, "width"), integer(message, "height"),
                integer(message, "density"));
    }

    static JSONObject window(long id, long generation) throws JSONException {
        return new JSONObject().put("window", id).put("generation", generation);
    }
}
