package org.local.emulatte.probe;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.function.Supplier;

/** Keep successful fields when another query fails, including native library loading. */
final class Report {
    interface Query {
        void run() throws Exception;
    }

    final JSONObject root = new JSONObject();
    private final JSONArray errors = new JSONArray();

    Report() throws JSONException {
        root.put("schema", 2).put("errors", errors);
    }

    void read(String path, Query query) throws JSONException {
        try {
            query.run();
        } catch (Exception | LinkageError error) {
            errors.put(new JSONObject().put("path", path)
                    .put("class", error.getClass().getName())
                    .put("message", error.getMessage() == null ? JSONObject.NULL : error.getMessage()));
        }
    }

    void readServiceAvailability(String path, Supplier<?> lookup) throws JSONException {
        read(path, () -> root.put(path, lookup.get() != null));
    }

    static String version(int packed) {
        return ((packed >>> 22) & 127) + "." + ((packed >>> 12) & 1023) + "." + (packed & 4095);
    }
}
