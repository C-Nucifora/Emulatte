package android.hardware.display;

import android.view.Display;

public class DisplayManager {
    public final Display[] panels = {new Display(0, 0), new Display(7, 3), new Display(12, 4)};
    public Display[] getDisplays() { return panels; }
    public Display getDisplay(int id) {
        for (Display display : panels) {
            if (display.getDisplayId() == id) return display;
        }
        return null;
    }
}
