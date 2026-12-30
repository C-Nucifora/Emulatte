package android.app;

import android.content.Intent;
import android.os.IBinder;

public class ActivityClient {
    /** Android keeps the token while replacing the activity instance. */
    public static class Task implements IBinder {
        public int requestCode = -1, finishCalls;
        public boolean removed, moved, unavailable;
        public boolean moveDenied, childFinishFails, finishDenied;
    }

    private static final ActivityClient INSTANCE = new ActivityClient();
    public static ActivityClient getInstance() { return INSTANCE; }

    private static Task task(IBinder token) {
        Task task = (Task) token;
        if (task.unavailable) throw new IllegalStateException();
        return task;
    }

    public int getTaskForActivity(IBinder token, boolean onlyRoot) {
        return task(token).removed ? ActivityTaskManager.INVALID_TASK_ID : 1;
    }

    public boolean finishActivity(IBinder token, int result, Intent data, int mode) {
        if (mode != Activity.FINISH_TASK_WITH_ROOT_ACTIVITY) throw new AssertionError();
        Task target = task(token);
        target.finishCalls++;
        if (target.finishDenied) return false;
        target.removed = true;
        return true;
    }
}
