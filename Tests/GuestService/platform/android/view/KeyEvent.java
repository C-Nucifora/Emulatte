package android.view;

public record KeyEvent(long down, long time, int action, int code, int getRepeatCount, int meta,
                       int device, int getScanCode, int flags, int source) {
    public static final int ACTION_DOWN = 0, ACTION_UP = 1, FLAG_SOFT_KEYBOARD = 2,
            FLAG_KEEP_TOUCH_MODE = 4;
    public static int getMaxKeyCode() { throw new AssertionError(); }
}
