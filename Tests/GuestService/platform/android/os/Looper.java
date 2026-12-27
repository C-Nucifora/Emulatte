package android.os;

import java.util.ArrayDeque;

/** One queue for the whole test. Nothing runs until the test asks. */
public class Looper {
    private static final ArrayDeque<Runnable> queue = new ArrayDeque<>();

    static synchronized void add(Runnable task) { queue.add(task); }
    private static synchronized Runnable next() { return queue.poll(); }

    public static void drain() {
        for (Runnable task; (task = next()) != null;) {
            task.run();
        }
    }
}
