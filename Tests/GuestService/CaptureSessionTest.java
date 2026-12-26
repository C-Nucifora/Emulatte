package org.local.emulatte.guest;

import java.nio.ByteBuffer;

import static org.local.emulatte.guest.CaptureSession.Probe;

/** Capture invariants independent of the Android display stack. */
final class CaptureSessionTest {
    public static void main(String[] args) throws RequestException {
        refused("refused", () -> CaptureSession.open(0, 0, 100));
        refused("refused", () -> CaptureSession.open(1L << 32, 0, 100));
        refused("refused", () -> CaptureSession.open(1, 0, 0));
        refused("refused", () -> CaptureSession.open(1, 0, 3_600_001));
        try (CaptureSession other = CaptureSession.open(2, 10, 50)) {
            check(other.remaining(59, SharingState.ALLOWED) == 1);
            refused("unavailable", () -> other.remaining(60, SharingState.ALLOWED));
            refused("unavailable", () -> other.observe(panel(0), 16));
        }
        String old;
        try (CaptureSession first = CaptureSession.open(1, 10, 3_600_000)) {
            old = first.token;
            refused("busy", () -> CaptureSession.open(1, 10, 100));
            refused("locked", () -> first.remaining(20, SharingState.LOCKED));
            refused("unavailable", () -> first.remaining(20, SharingState.UNAVAILABLE));
            refused("unavailable", () -> first.remaining(5_010, SharingState.ALLOWED));
            refused("busy", () -> CaptureSession.open(2, 10, 50));
            check(first.observe(marked(), 16) == Probe.SENSITIVE);
            refused("unavailable", () -> first.observe(panel(0), 16));
            CaptureSession.stop(2, old);
            check(first.remaining(20, SharingState.ALLOWED) == 100);
            CaptureSession.stop(1, old);
            refused("unavailable", () -> first.remaining(21, SharingState.ALLOWED));
            refused("busy", () -> CaptureSession.open(1, 22, 100));
        }

        try (CaptureSession session = CaptureSession.open(1, 10, 10_000)) {
            CaptureSession.stop(1, old);
            check(session.remaining(20, SharingState.ALLOWED) == 100);
            proof(session);
            check(session.remaining(5_010, SharingState.ALLOWED) == 100);
            refused("locked", () -> session.remaining(5_020, SharingState.LOCKED));
            refused("unavailable", () -> session.remaining(10_010, SharingState.ALLOWED));
            pixels(session);
        }
        trace();
        termination();
        System.out.println("Capture session tests passed");
    }

    private static void termination() throws RequestException {
        java.util.List<String> log = new java.util.ArrayList<>();
        CaptureTrace trace = new CaptureTrace(log::add);
        try (CaptureSession session = CaptureSession.open(1, 10, 10_000, trace)) {
            proof(session);
            trace.step("first_frame_sent");
            CaptureSession.stop(1, session.token);
            try {
                session.remaining(100, SharingState.ALLOWED);
                throw new AssertionError("stopped session still running");
            } catch (RequestException e) {
                trace.failed(e);
            }
            check(log.size() == 2);
            check(log.get(1).contains("source=guest ended after=first_frame_sent reason=stopped "));
            check(!log.toString().contains(session.token));
        }
        trace = new CaptureTrace(log::add);
        trace.step("first_frame_sent");
        trace.failed(new IllegalStateException("private detail"));
        check(log.get(3).contains("reason=exception type=IllegalStateException at=org.local.emulatte.guest."));
        check(!log.get(3).contains("private detail"));
    }

    private static void trace() throws RequestException {
        java.util.List<String> log = new java.util.ArrayList<>();
        CaptureTrace trace = new CaptureTrace(log::add);
        try (CaptureSession session = CaptureSession.open(1, 0, 10_000, trace)) {
            trace.step("panel_shown");
            trace.probeFrame(marked(), 16, 1234, Probe.INITIAL);
            ByteBuffer mixed = panel(0xffff00);
            mixed.put(4 * (16 * 8 + 6), (byte) 0);
            trace.probeFrame(mixed, 16, 1235, Probe.SENSITIVE);
            try {
                session.remaining(5_000, SharingState.ALLOWED);
                throw new AssertionError();
            } catch (RequestException e) {
                trace.failed(e);
            }
            check(log.get(0).matches("ns=[0-9]+ source=guest step=panel_shown"));
            check(log.get(1).endsWith("left=00ff00 edge=0000ff centre=ffff00 right=00ff00"));
            check(log.get(2).contains("sample=2 image_ns=1235") && log.get(2).contains("centre=mixed"));
            check(log.get(3).contains("failed after=panel_shown reason=startup_deadline samples=2"));
            check(!log.toString().contains(session.token));
        }
        check(log.get(3).contains(" at=org.local.emulatte.guest.CaptureSession.unavailable:"));
        check(log.get(3).contains(" message=\"Android could not verify a protected display mirror.\""));

        trace.step("source_checked");
        try {
            Class.forName("missing.framework.Flags");
            throw new AssertionError();
        } catch (ClassNotFoundException e) {
            trace.failed(e);
        }
        String missing = log.get(log.size() - 1);
        check(missing.contains("type=ClassNotFoundException"));
        check(missing.contains(" at=org.local.emulatte.guest.CaptureSessionTest.trace:"));
        check(missing.endsWith(" message=\"missing.framework.Flags\""));

        // A framework exception can have no guest frames. Use the reflective caller.
        Throwable target = new IllegalStateException("line one\nline \"two\"\r");
        target.setStackTrace(new StackTraceElement[0]);
        trace.failed(new java.lang.reflect.InvocationTargetException(target));
        String wrapped = log.get(log.size() - 1);
        check(wrapped.contains("type=IllegalStateException at=org.local.emulatte.guest.CaptureSessionTest.trace:"));
        check(wrapped.endsWith(" message=\"line one\\nline \\\"two\\\"\\r\""));
        trace.failed(new IllegalArgumentException());
        check(log.get(log.size() - 1).endsWith(" message=null"));
    }

    private static void proof(CaptureSession session) throws RequestException {
        ByteBuffer blank = ByteBuffer.allocate(16 * 16 * 4);
        ByteBuffer hidden = panel(0);
        check(session.observe(blank, 16) == Probe.INITIAL);
        check(session.observe(panel(0xffff00), 16) == Probe.INITIAL);
        refused("unavailable", session::start);
        check(session.observe(marked(), 16) == Probe.SENSITIVE);
        check(session.observe(marked(), 16) == Probe.SENSITIVE); // queued old draw
        check(session.observe(panel(0xffff00), 16) == Probe.MIRROR);
        check(session.observe(blank, 16) == Probe.MIRROR);
        check(session.observe(panel(1), 16) == Probe.MIRROR);
        hidden.put((8 * 16 + 5) * 4, (byte) 1); // One visible red pixel.
        check(session.observe(hidden, 16) == Probe.MIRROR);
        refused("unavailable", session::start);
        check(!session.started());
        session.observe(panel(0), 16);
        session.start();
        check(session.started());
    }

    private static ByteBuffer marked() {
        ByteBuffer data = panel(0xffff00);
        for (int y = 4; y < 12; y++) data.putInt((y * 16 + 4) * 4, 0x0000ffff);
        return data;
    }

    private static ByteBuffer panel(int colour) {
        ByteBuffer data = ByteBuffer.allocate(16 * 16 * 4);
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                int rgb = x >= 4 && x < 12 && y >= 4 && y < 12 ? colour : 0x00ff00;
                data.putInt(rgb << 8 | 255);
            }
        }
        return data.flip();
    }

    private static void pixels(CaptureSession session) throws RequestException {
        ByteBuffer padded = ByteBuffer.allocateDirect(16);
        padded.putInt(-1).putInt(1).putInt(-1).putInt(2).flip().position(4);
        ByteBuffer packed = session.pixels(padded, 1, 2, 8);
        check(packed.isDirect() && packed.remaining() == 8);
        check(packed.getInt() == 1 && packed.getInt() == 2);
        check(session.pixels(padded, 1, 2, 8) == packed);
        ByteBuffer borrowed = session.pixels(padded, 1, 2, 4);
        padded.putInt(4, 1234);
        check(borrowed.remaining() == 8 && borrowed.getInt() == 1234);
        refused("unavailable", () -> session.pixels(padded, 1, 2, 9));
        refused("unavailable", () -> session.pixels(padded, 2, 1, 4));
        refused("unavailable", () -> session.pixels(padded, Integer.MAX_VALUE, 1, 4));
    }

    private static void refused(String code, Wire.AccessCheck action) {
        try {
            action.check();
            throw new AssertionError("expected " + code);
        } catch (RequestException e) {
            check(code.equals(e.getCode()));
        }
    }

    private static void check(boolean condition) {
        if (!condition) throw new AssertionError();
    }
}
