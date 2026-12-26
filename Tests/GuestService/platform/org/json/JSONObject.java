package org.json;

import java.util.LinkedHashMap;
import java.util.Map;

public class JSONObject {
    private final Map<String, Object> values = new LinkedHashMap<>();

    public JSONObject() {}
    public JSONObject(Map<String, ?> initial) { values.putAll(initial); }
    public Object opt(String name) { return values.get(name); }
    public boolean has(String name) { return values.containsKey(name); }
    public JSONObject put(String key, Object value) throws JSONException {
        values.put(key, value);
        return this;
    }

    @Override
    public String toString() {
        StringBuilder out = new StringBuilder("{");
        values.forEach((key, value) -> out.append(out.length() == 1 ? "" : ",").append('"').append(key)
                .append("\":").append(value instanceof String text ? '"' + text + '"' : value));
        return out.append('}').toString();
    }
}
