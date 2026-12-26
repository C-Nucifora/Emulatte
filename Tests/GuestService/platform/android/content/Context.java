package android.content;

public class Context {
    public <T> T getSystemService(Class<T> type) {
        return type.cast(new android.hardware.display.DisplayManager());
    }
}
