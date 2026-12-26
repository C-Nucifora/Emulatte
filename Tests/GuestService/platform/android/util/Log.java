package android.util;

public class Log {
    /** Tests that make a listener or a connection fail on purpose set this. */
    public static volatile boolean expected;
    public static final java.util.List<String> warnings = new java.util.ArrayList<>();
    public static void w(String tag, String message) {
        if (!expected) throw new AssertionError(message);
        warnings.add(message);
    }
    public static void i(String tag, String message) { if (!expected) throw new AssertionError(message); }
    public static void e(String tag, String message, Throwable error) { if (!expected) throw new AssertionError(error); }
    public static void e(String tag, String message) { if (!expected) throw new AssertionError(message); }
}
