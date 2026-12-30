package android.os;

public class PersistableBundle extends Bundle {
    private final java.util.Set<String> flags = new java.util.HashSet<>();
    public boolean getBoolean(String key) { return flags.contains(key); }
    public void putBoolean(String key, boolean value) {
        if (value) flags.add(key);
        else flags.remove(key);
    }
}
