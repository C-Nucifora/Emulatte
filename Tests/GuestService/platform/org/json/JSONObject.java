package org.json;

public record JSONObject(java.util.Map<String, ?> values) {
    public Object opt(String name) { return values.get(name); }
}
