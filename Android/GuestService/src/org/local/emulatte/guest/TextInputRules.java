package org.local.emulatte.guest;

/** Text input checks that use no Android classes, so the host tests can run them. */
final class TextInputRules {
    /** The engine has 16 scanouts. Android reports a scanout's index as the display's port. */
    static final int PORTS = 16;

    /**
     * UTF-16 units in one commit or composition. Dictation sends a sentence at a time, so this
     * is generous. The Mac splits longer text. A binder transaction holds about 1 MiB.
     */
    static final int MAX_TEXT = 16_384;

    // android.text.InputType
    private static final int TYPE_MASK_CLASS = 0x0000000f;
    private static final int TYPE_MASK_VARIATION = 0x00000ff0;
    private static final int TYPE_CLASS_TEXT = 0x00000001;
    private static final int TYPE_CLASS_NUMBER = 0x00000002;
    private static final int TYPE_TEXT_VARIATION_PASSWORD = 0x00000080;
    private static final int TYPE_TEXT_VARIATION_VISIBLE_PASSWORD = 0x00000090;
    private static final int TYPE_TEXT_VARIATION_WEB_PASSWORD = 0x000000e0;
    private static final int TYPE_NUMBER_VARIATION_PASSWORD = 0x00000010;

    /** KeyEvent's META_SHIFT_MASK, META_ALT_MASK, META_CTRL_MASK and META_META_MASK. */
    private static final int META_MODIFIERS = 0xc1 | 0x32 | 0x7000 | 0x70000;

    // android.view.Surface
    private static final int ROTATION_90 = 1;
    private static final int ROTATION_180 = 2;
    private static final int ROTATION_270 = 3;

    private TextInputRules() {}

    static int port(long port) throws RequestException {
        if (port < 0 || port >= PORTS) {
            throw new RequestException("port " + port + " is outside 0.." + (PORTS - 1));
        }
        return (int) port;
    }

    /** Linux's KEY_MAX. The engine's keyboard sends Linux key codes. */
    static final int MAX_KEY_CODE = 0x2ff;

    /**
     * Whether text has to keep its place relative to this key, given as the engine's key code.
     * Control, Shift, Alt, Caps Lock and Meta do not change what an operation types, so the Mac
     * does not name them and they need no place. Runtime/Input/TextKeys.swift has the same list.
     */
    static boolean isOrderedKey(int code) {
        return switch (code) {
            case 29, 97, 42, 54, 56, 100, 58, 125, 126 -> false;
            default -> code > 0 && code <= MAX_KEY_CODE;
        };
    }

    /** Includes passwords that the editor shows in clear text. */
    static boolean isPassword(int inputType) {
        return isPasswordVariation(inputType) || (inputType & (TYPE_MASK_CLASS | TYPE_MASK_VARIATION))
                == (TYPE_CLASS_TEXT | TYPE_TEXT_VARIATION_VISIBLE_PASSWORD);
    }

    /** EditorInfo uses these three variations to withhold surrounding text. */
    static boolean isPasswordVariation(int inputType) {
        int kind = inputType & (TYPE_MASK_CLASS | TYPE_MASK_VARIATION);
        return kind == (TYPE_CLASS_TEXT | TYPE_TEXT_VARIATION_PASSWORD)
                || kind == (TYPE_CLASS_TEXT | TYPE_TEXT_VARIATION_WEB_PASSWORD)
                || kind == (TYPE_CLASS_NUMBER | TYPE_NUMBER_VARIATION_PASSWORD);
    }

    /**
     * Android's screen lock password or PIN, where it is chosen, confirmed or entered. The lock
     * screen also appears before this service starts, when only the raw keyboard can type. The
     * raw keyboard uses Android's key map and the Mac session uses the Mac's layout. Typing the
     * same secret through both could lock a user out, so it always goes through the raw keyboard.
     * This also catches the other passwords in Settings, such as Wi-Fi.
     */
    static boolean isLockCredential(String packageName, int inputType) {
        return isPassword(inputType)
                && ("com.android.systemui".equals(packageName)
                        || "com.android.settings".equals(packageName));
    }

    /**
     * How often the Mac hears that an app has yet to run what it typed. It gives a silent guest
     * up after five seconds.
     */
    static final long BUSY_REPORT_MILLIS = 1_000;

    /** Android shows the lock screen's password and PIN on its first display. */
    static final int LOCK_SCREEN_PORT = 0;

    /**
     * Whether the raw keyboard types a password on this port, where the Mac hears of no editor.
     * {@code credentialPort} is the port of a field that {@link #isLockCredential} describes, or
     * negative for none. The PIN pad of the lock screen is no field at all, so its state counts.
     */
    static boolean takesRawPassword(int port, int credentialPort, boolean lockScreenAsks) {
        return port == credentialPort || (port == LOCK_SCREEN_PORT && lockScreenAsks);
    }

    /** Takes KeyEvent.getMaxKeyCode() as the last code. */
    static boolean isKey(long code, long meta, int lastCode) {
        return code > 0 && code <= lastCode && (meta & ~(long) META_MODIFIERS) == 0;
    }

    /**
     * Turns a rectangle on a rotated display into the panel's own orientation, which is what the
     * Mac draws. Takes the rotated display's size. Returns left, top, right, bottom, then the
     * panel's width and height.
     */
    static int[] panelRect(float left, float top, float right, float bottom,
            int width, int height, int rotation) {
        float l = left;
        float t = top;
        float r = right;
        float b = bottom;
        int w = width;
        int h = height;
        switch (rotation) {
            case ROTATION_90 -> {
                l = height - bottom;
                t = left;
                r = height - top;
                b = right;
                w = height;
                h = width;
            }
            case ROTATION_180 -> {
                l = width - right;
                t = height - bottom;
                r = width - left;
                b = height - top;
            }
            case ROTATION_270 -> {
                l = top;
                t = width - right;
                r = bottom;
                b = width - left;
                w = height;
                h = width;
            }
            default -> { }
        }
        return new int[] {
            (int) Math.floor(l), (int) Math.floor(t), (int) Math.ceil(r), (int) Math.ceil(b), w, h,
        };
    }
}
