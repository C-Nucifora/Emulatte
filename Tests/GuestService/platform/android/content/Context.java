package android.content;

public class Context {
    public static final int MODE_PRIVATE = 0;
    public final android.hardware.display.DisplayManager displays = new android.hardware.display.DisplayManager();
    public final ContentResolver resolver = new ContentResolver();
    public final SharedPreferences prefs = new SharedPreferences();

    public Context createDeviceProtectedStorageContext() { return this; }
    public ContentResolver getContentResolver() { return resolver; }
    public SharedPreferences getSharedPreferences(String name, int mode) { return prefs; }
    public String getPackageName() { return "org.local.emulatte.guest"; }

    public <T> T getSystemService(Class<T> type) {
        return type.cast(displays);
    }
}
