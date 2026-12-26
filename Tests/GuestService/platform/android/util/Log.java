package android.util;

public class Log {
    public static void w(String tag, String message) { throw new AssertionError(message); }
    public static void i(String tag, String message) { throw new AssertionError(message); }
    public static void e(String tag, String message, Throwable error) { throw new AssertionError(error); }
    public static void e(String tag, String message) { throw new AssertionError(message); }
}
