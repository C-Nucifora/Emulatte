package android.os;

public class Bundle {
    private final java.util.Map<String, String> strings = new java.util.HashMap<>();
    public String getString(String key) { return strings.get(key); }
    public boolean containsKey(String key) { return strings.containsKey(key); }
    public void putString(String key, String value) { strings.put(key, value); }
    public int getInt(String key) { throw new AssertionError(); }
    public <T> T getParcelable(String key, Class<T> type) { return null; }
    public CharSequence getCharSequence(String key) { return null; }
    public void putCharSequence(String key, CharSequence value) {}
    public void putInt(String key, int value) {}
    public void putFloat(String key, float value) {}
    public void putParcelable(String key, Object value) {}
}
