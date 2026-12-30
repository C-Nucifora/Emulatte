package android.app;

import android.os.Bundle;

public class ActivityOptions {
    public static ActivityOptions makeBasic() { return new ActivityOptions(); }
    public ActivityOptions setLaunchDisplayId(int display) { return this; }
    public Bundle toBundle() { return new Bundle(); }
}
