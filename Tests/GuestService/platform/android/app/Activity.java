package android.app;

import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.os.IBinder;

public class Activity extends Context {
    public static final int RESULT_OK = -1, RESULT_CANCELED = 0, FINISH_TASK_WITH_ROOT_ACTIVITY = 1;
    public ActivityClient.Task task;
    public Intent intent;
    private boolean finishing;

    protected void onCreate(Bundle state) {}
    protected void onResume() {}
    public void resume() { onResume(); }
    protected void onDestroy() {}
    protected void onActivityResult(int request, int result, Intent data) {}
    public Intent getIntent() { return intent; }
    public IBinder getActivityToken() { return task; }
    public PackageManager getPackageManager() { return new PackageManager(); }
    public boolean isChangingConfigurations() { return false; }
    public boolean isFinishing() { return finishing; }
    public void finish() { finishing = true; }
    public void finishActivity(int request) {
        if (task.childFinishFails) throw new IllegalStateException();
    }
    public void finishAndRemoveTask() {
        if (ActivityClient.getInstance().finishActivity(task, RESULT_CANCELED, null,
                FINISH_TASK_WITH_ROOT_ACTIVITY)) finish();
    }
    public boolean moveTaskToBack(boolean nonRoot) {
        if (task.moveDenied) return false;
        task.moved = true;
        return true;
    }
    public void startActivityForResult(Intent picker, int request, Bundle options) {
        if (task.requestCode != -1) throw new AssertionError("picker launched twice");
        task.requestCode = request;
    }
}
