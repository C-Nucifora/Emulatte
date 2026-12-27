package android.os;

public class SystemClock {
    public static long now;
    public static void sleep(long millis) { now += millis; }
    /** Time that the guest has slept. Only the elapsed clock counts it. */
    public static long asleep;
    public static long elapsedRealtime() { return now + asleep; }
    public static long uptimeMillis() { return now; }
}
