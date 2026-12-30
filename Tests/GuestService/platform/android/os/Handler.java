package android.os;

public class Handler {
    private final Looper looper;
    public Handler(Looper looper) { this.looper = looper; }
    public boolean post(Runnable task) { looper.post(task); return true; }
    public void removeCallbacks(Runnable task) { Looper.remove(task); }

    public boolean postDelayed(Runnable task, long delay) {
        if (delay <= 0) return post(task);
        Looper.delay(task, delay);
        return true;
    }
    public boolean postAtTime(Runnable task, long time) {
        return postDelayed(task, time - SystemClock.uptimeMillis());
    }
}
