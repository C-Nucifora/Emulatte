package android.hardware.display;

import android.view.Display;

public class DisplayManager {
    public static final long EVENT_TYPE_DISPLAY_CHANGED = 2, EVENT_TYPE_DISPLAY_REMOVED = 4;
    public interface DisplayListener {
        void onDisplayAdded(int id);
        void onDisplayChanged(int id);
        void onDisplayRemoved(int id);
    }
    public DisplayListener listener;
    public Runnable registering = () -> {};
    public void registerDisplayListener(java.util.concurrent.Executor executor, long events,
            DisplayListener callback) {
        registering.run();
        listener = callback;
    }
    public void unregisterDisplayListener(DisplayListener callback) { listener = null; }

    public final Display[] panels = {new Display(0, 0), new Display(7, 3), new Display(12, 4)};
    public Display[] getDisplays() { return panels; }
    public Display getDisplay(int id) {
        for (Display display : panels) {
            if (display.getDisplayId() == id) return display;
        }
        return null;
    }
}
