package android.accessibilityservice;

import android.content.Context;
import android.content.Intent;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityWindowInfo;

import java.util.List;
import java.util.Map;

public abstract class AccessibilityService extends Context {
    public final Map<Integer, List<AccessibilityWindowInfo>> windows = new java.util.HashMap<>();
    public Runnable onWindows = () -> {};
    public Map<Integer, List<AccessibilityWindowInfo>> getWindowsOnAllDisplays() {
        onWindows.run();
        return windows;
    }
    public int clears;
    public Runnable onClear = () -> {};
    public boolean clearCache() { clears++; onClear.run(); return true; }
    public void disableSelf() {}
    protected abstract void onServiceConnected();
    public abstract void onAccessibilityEvent(AccessibilityEvent event);
    public abstract void onInterrupt();
    public abstract boolean onUnbind(Intent intent);
    public void onDestroy() {}
}
