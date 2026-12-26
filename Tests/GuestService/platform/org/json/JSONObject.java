package org.json;

import java.util.HashMap;
import java.util.Map;

public class JSONObject {
    private final Map<String, Object> values = new HashMap<>();

    public JSONObject() {}
    public JSONObject(Map<String, ?> initial) { values.putAll(initial); }
    public Object opt(String name) { return values.get(name); }
    public JSONObject put(String key, Object value) { values.put(key, value); return this; }
}
