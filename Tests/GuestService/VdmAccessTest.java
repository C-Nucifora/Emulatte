package org.local.emulatte.guest;

import java.util.Objects;

final class VdmAccessTest {
    public static void main(String[] args) {
        SharingState unlocked = SharingState.check(() -> true, () -> false, () -> false);
        SharingState swipe = SharingState.check(() -> true, () -> false, () -> true);
        SharingState device = SharingState.check(() -> true, () -> true, () -> false);
        SharingState.Query failed = () -> { throw new IllegalStateException(); };
        expect(null, VdmAccess.refusal(unlocked, () -> true));
        expect("display asleep", VdmAccess.refusal(unlocked, () -> false));
        expect("locked", VdmAccess.refusal(swipe, () -> true));
        expect("locked", VdmAccess.refusal(device, () -> false));
        expect("unavailable", VdmAccess.refusal(SharingState.UNAVAILABLE, () -> true));
        expect("unavailable", VdmAccess.refusal(unlocked, failed));
        System.out.println("pass: virtual windows check sharing and display 0 separately");
    }

    private static void expect(String expected, String actual) {
        if (!Objects.equals(expected, actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
