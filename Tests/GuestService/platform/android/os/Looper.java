package android.os;

import java.util.ArrayDeque;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** Nothing runs until the test asks. */
public class Looper {
    private static final Looper main = new Looper();
    private final Thread owner = Thread.currentThread();
    private static final LinkedBlockingQueue<Runnable> incoming = new LinkedBlockingQueue<>();
    private static final ArrayDeque<Runnable> queue = new ArrayDeque<>();

    public static Looper getMainLooper() { return main; }
    void post(Runnable task) {
        if (this == main && Thread.currentThread() != owner) incoming.add(task);
        else add(task);
    }
    static synchronized void add(Runnable task) { queue.add(task); }
    static synchronized void remove(Runnable task) { queue.removeIf(item -> item == task); }
    private static synchronized Runnable next() { return queue.poll(); }

    /** Hold a worker's reply while the main thread changes editors. */
    public static Runnable take() throws InterruptedException {
        Runnable task = incoming.poll(5, TimeUnit.SECONDS);
        if (task == null) throw new AssertionError("missing main thread callback");
        return task;
    }

    public static void drain() {
        for (Runnable task; (task = next()) != null;) {
            task.run();
        }
    }
}
