package android.view;

public interface WindowManager {
    record WindowMetrics(android.graphics.Rect getBounds) {}
    WindowMetrics getMaximumWindowMetrics();
}
