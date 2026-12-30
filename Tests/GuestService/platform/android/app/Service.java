package android.app;

import android.content.Context;
import android.content.Intent;
import android.os.IBinder;

public abstract class Service extends Context {
    public static final int START_NOT_STICKY = 2, START_REDELIVER_INTENT = 3;
    public int stoppedThrough;

    public abstract IBinder onBind(Intent intent);
    public abstract int onStartCommand(Intent intent, int flags, int startId);
    public void stopSelf(int startId) { stoppedThrough = startId; }
}
