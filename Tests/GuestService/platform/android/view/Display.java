package android.view;

public class Display {
    public static final int INVALID_DISPLAY = -1;
    private final int id;
    public int port;

    public Display(int id, int port) {
        this.id = id;
        this.port = port;
    }

    public int getDisplayId() { return id; }
    public boolean getDisplayInfo(DisplayInfo info) {
        info.address = new DisplayAddress(port);
        return true;
    }

    public record Mode(int getPhysicalWidth, int getPhysicalHeight) {}
}
