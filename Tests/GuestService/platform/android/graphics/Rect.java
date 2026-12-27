package android.graphics;

public class Rect {
    public int left, top, right = 100, bottom = 100;
    public int width() { return right - left; }
    public int height() { return bottom - top; }
}
