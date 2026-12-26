package android.util;

public class Log {
    public static void e(String tag, String message) { throw new AssertionError(message); }
}
