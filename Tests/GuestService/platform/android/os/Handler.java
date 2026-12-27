package android.os;

public class Handler {
    private final Looper looper;
    public Handler(Looper looper) { this.looper = looper; }
    public boolean post(Runnable task) { looper.post(task); return true; }
    public void removeCallbacks(Runnable task) { Looper.remove(task); }

    // The IME tests hold uptime fixed. No future timer falls due.
    public boolean postDelayed(Runnable task, long delay) { return delay > 0 || post(task); }
    public boolean postAtTime(Runnable task, long time) {
        return postDelayed(task, time - SystemClock.uptimeMillis());
    }
}
