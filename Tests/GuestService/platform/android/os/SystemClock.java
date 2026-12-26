package android.os;

public class SystemClock {
    public static long now;
    public static void sleep(long millis) { now += millis; }
    public static long elapsedRealtime() { return now; }
    public static long uptimeMillis() { return now; }
}
