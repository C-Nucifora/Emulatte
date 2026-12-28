package org.local.emulatte.lab;

/** Only a matching up changes a valid count. Any bad sample invalidates the whole run. */
final class TapMarker {
    private static final int INVALID = 15;
    private final int token;
    private int count;
    private int pointer = -1;

    TapMarker(int token) {
        this.token = token;
    }

    void down(int id, float x, float y) {
        // Android assigns pointer IDs in the range 0 through 31.
        if (count >= 10 || pointer != -1 || id < 0 || id > 31 || !inside(x, y)) {
            reject();
            return;
        }
        pointer = id;
    }

    void move(int id, float x, float y) {
        if (pointer == -1 || id != pointer || !inside(x, y)) {
            reject();
        }
    }

    void up(int id, float x, float y) {
        move(id, x, y);
        if (count != INVALID) {
            count++;
            pointer = -1;
        }
    }

    void reject() {
        count = INVALID;
        pointer = -1;
    }

    long word() {
        return (0xd2L << 32) | ((long) token << 8) | (count << 4) | (count ^ 15);
    }

    private static boolean inside(float x, float y) {
        float dx = x - 360;
        float dy = y - 640;
        return dx * dx + dy * dy <= 48 * 48;
    }
}
