package org.local.emulatte.lab;

import java.util.function.Consumer;

/** Run with java -ea on the host. */
public final class TapMarkerTest {
    public static void main(String[] args) {
        assert new TapMarker(1).word() == 0xd20000010fL;
        assert new TapMarker(0xffffff).word() == 0xd2ffffff0fL;
        TapMarker taps = new TapMarker(0x89abcd);
        int[] suffix = {0x0f, 0x1e, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78, 0x87, 0x96, 0xa5};
        for (int i = 0; i < 10; i++) {
            taps.down(i, 360, 640);
            taps.move(i, 312, 640);
            assert taps.word() == (0xd289abcd00L | suffix[i]);
            taps.up(i, 360, 688);
            assert taps.word() == (0xd289abcd00L | suffix[i + 1]);
        }
        taps.down(0, 360, 640);
        assert taps.word() == 0xd289abcdf0L;
        taps.up(0, 360, 640);
        assert taps.word() == 0xd289abcdf0L;

        rejected(t -> t.down(-1, 360, 640));
        rejected(t -> t.down(32, 360, 640));
        rejected(t -> t.down(0, 400, 680));
        rejected(t -> t.move(0, 360, 640));
        rejected(t -> t.up(0, 360, 640));
        duringTap(TapMarker::reject);
        duringTap(t -> t.down(1, 360, 640));
        duringTap(t -> t.down(2, 360, 640));
        duringTap(t -> t.move(2, 360, 640));
        duringTap(t -> t.move(1, 360, 591.9f));
        duringTap(t -> t.move(1, Float.NaN, 640));
        duringTap(t -> t.up(2, 360, 640));
        duringTap(t -> t.up(1, 409, 640));
        duringTap(t -> {
            t.up(1, 360, 640);
            t.up(1, 360, 640);
        });
    }

    private static void duringTap(Consumer<TapMarker> event) {
        rejected(t -> {
            t.down(1, 360, 640);
            event.accept(t);
        });
    }

    private static void rejected(Consumer<TapMarker> event) {
        TapMarker taps = new TapMarker(1);
        event.accept(taps);
        assert taps.word() == 0xd2000001f0L;
        taps.up(1, 360, 640);
        taps.down(1, 360, 640);
        taps.up(1, 360, 640);
        assert taps.word() == 0xd2000001f0L;
    }
}
