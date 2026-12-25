package org.local.emulatte.guest.vdm;

/** InputFlinger maps the touchscreen's original axes onto the current display. */
record Geometry(int width, int height, int density) {
    Geometry {
        if (width <= 0 || height <= 0 || density <= 0) {
            throw new IllegalArgumentException("size and density must be positive");
        }
        Math.multiplyExact((long) width * height, 4);
    }

    long bytes() {
        return (long) width * height * 4;
    }

    static float axis(int pixel, int currentSize, int originalSize) {
        if (pixel < 0 || pixel >= currentSize) {
            throw new IllegalArgumentException("touch outside display");
        }
        return (float) ((long) pixel * originalSize / currentSize);
    }
}
