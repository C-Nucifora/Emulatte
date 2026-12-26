package org.local.emulatte.mirror;

/** Synthetic RGBA rows for the mirror helper, without a running SystemUI. */
public final class ShadeTest {
    public static void main(String[] args) {
        byte[] data = new byte[128 * 4];
        assert Shade.label(data, 64, 2).equals("unknown");
        row(data, 0, 0xff00ff, false);
        assert Shade.label(data, 64, 2).equals("unknown");
        row(data, 0, 0xff00ff, true);
        assert Shade.label(data, 64, 2).equals("private");
        row(data, 1, 0x00ffff, true);
        assert Shade.label(data, 64, 2).equals("both");
        row(data, 0, 0, false);
        assert Shade.label(data, 64, 2).equals("public");
    }

    private static void row(byte[] pixels, int y, int rgb, boolean ink) {
        for (int x = 0; x < 64; x++) {
            int index = (y * 64 + x) * 4;
            int colour = ink && x == 32 ? 0 : rgb;
            pixels[index] = (byte) (colour >> 16);
            pixels[index + 1] = (byte) (colour >> 8);
            pixels[index + 2] = (byte) colour;
            pixels[index + 3] = (byte) 255;
        }
    }
}
