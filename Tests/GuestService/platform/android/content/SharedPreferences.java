package android.content;

import java.util.HashMap;
import java.util.Map;

public class SharedPreferences {
    private final Map<String, Object> saved = new HashMap<>();
    private final Map<String, Object> pending = new HashMap<>();

    public boolean contains(String key) { return saved.containsKey(key); }
    public String getString(String key, String fallback) { return (String) saved.getOrDefault(key, fallback); }
    public boolean getBoolean(String key, boolean fallback) { return (boolean) saved.getOrDefault(key, fallback); }
    public SharedPreferences edit() { return this; }
    public SharedPreferences putString(String key, String value) { pending.put(key, value); return this; }
    public SharedPreferences putBoolean(String key, boolean value) { pending.put(key, value); return this; }
    public boolean commit() { saved.putAll(pending); pending.clear(); return true; }
}
