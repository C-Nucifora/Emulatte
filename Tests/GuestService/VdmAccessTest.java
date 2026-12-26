package org.local.emulatte.guest;

import java.util.Objects;

final class VdmAccessTest {
    public static void main(String[] args) {
        SharingState.Query yes = () -> true;
        SharingState.Query no = () -> false;
        SharingState phantom = SharingState.check(yes, no, yes, yes, no);
        SharingState swipe = SharingState.check(yes, no, yes, no, no);
        SharingState secure = SharingState.check(yes, no, yes, yes, yes);
        SharingState device = SharingState.check(yes, yes, no, yes, no);
        SharingState.Query failed = () -> { throw new IllegalStateException(); };
        expect(null, VdmAccess.refusal(phantom, () -> true));
        expect("display asleep", VdmAccess.refusal(phantom, () -> false));
        expect("locked", VdmAccess.refusal(swipe, () -> true));
        expect("locked", VdmAccess.refusal(secure, () -> true));
        expect("locked", VdmAccess.refusal(device, () -> false));
        expect("unavailable", VdmAccess.refusal(SharingState.UNAVAILABLE, () -> true));
        expect("unavailable", VdmAccess.refusal(phantom, failed));
        System.out.println("pass: virtual windows check sharing and display 0 separately");
    }

    private static void expect(String expected, String actual) {
        if (!Objects.equals(expected, actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
