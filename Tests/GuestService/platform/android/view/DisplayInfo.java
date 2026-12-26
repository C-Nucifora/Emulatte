package android.view;

public class DisplayInfo {
    public DisplayAddress address;
    public String uniqueId;
    public int rotation, logicalDensityDpi;
    public Display.Mode getMode() { return new Display.Mode(720, 1280); }
}
