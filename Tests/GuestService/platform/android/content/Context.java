package android.content;

public class Context {
    public static final int MODE_PRIVATE = 0, RECEIVER_NOT_EXPORTED = 4;
    public final android.hardware.display.DisplayManager displays = new android.hardware.display.DisplayManager();
    public final android.os.storage.StorageManager storage = new android.os.storage.StorageManager();
    public final ContentResolver resolver = new ContentResolver();
    public final SharedPreferences prefs = new SharedPreferences();
    public final ClipboardManager clipboard = new ClipboardManager();

    public Intent startedActivity;
    public void startActivity(Intent intent, android.os.Bundle opts) { startedActivity = intent; }
    public ComponentName startService(Intent intent) { throw new AssertionError(); }
    public boolean stopService(Intent intent) { throw new AssertionError(); }

    public Context createDeviceProtectedStorageContext() { return this; }
    public Context getApplicationContext() { return this; }
    public void unregisterReceiver(BroadcastReceiver receiver) {}
    public ContentResolver getContentResolver() { return resolver; }
    public SharedPreferences getSharedPreferences(String name, int mode) { return prefs; }
    public String getPackageName() { return "org.local.emulatte.guest"; }

    public <T> T getSystemService(Class<T> type) {
        if (type == ClipboardManager.class) return type.cast(clipboard);
        return type.cast(type == android.os.storage.StorageManager.class ? storage
                : type == android.os.UserManager.class ? new android.os.UserManager() : displays);
    }
    public Intent registerReceiver(BroadcastReceiver receiver, IntentFilter filter, int flags) {
        return null;
    }
}
