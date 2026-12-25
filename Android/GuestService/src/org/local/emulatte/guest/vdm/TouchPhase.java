package org.local.emulatte.guest.vdm;

/**
 * Wire touch actions. The virtual touchscreen registers a pressure axis, and InputReader
 * reads a pointer on such a device as a hover until it reports pressure above zero.
 */
enum TouchPhase {
    DOWN(true),
    MOVE(true),
    UP(false),
    CANCEL(false);

    /** The top of the 0 to 255 pressure range that the virtual touchscreen registers. */
    static final float FULL_PRESSURE = 255f;

    /** A one pixel contact fits the major axis range of every display size. */
    static final float CONTACT_SIZE = 1f;

    /** True while the pointer is on the screen and must report pressure. */
    final boolean touching;

    TouchPhase(boolean touching) {
        this.touching = touching;
    }

    static TouchPhase parse(String action) {
        return switch (action) {
            case "down" -> DOWN;
            case "move" -> MOVE;
            case "up" -> UP;
            case "cancel" -> CANCEL;
            default -> throw new IllegalArgumentException("unknown touch action");
        };
    }
}
