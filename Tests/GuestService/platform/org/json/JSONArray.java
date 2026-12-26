package org.json;

import java.util.ArrayList;
import java.util.List;

public class JSONArray {
    private final List<Object> values = new ArrayList<>();
    public int length() { return values.size(); }
    public Object opt(int i) { return values.get(i); }
    public void put(Object value) { values.add(value); }
}
