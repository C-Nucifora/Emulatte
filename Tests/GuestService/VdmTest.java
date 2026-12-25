package org.local.emulatte.guest.vdm;

import org.local.emulatte.guest.vdm.FrameLease.Retirement;

/** Host tests for display coordinates, one-shot launches and buffer ownership. */
final class VdmTest {
    public static void main(String[] args) {
        Geometry geometry = new Geometry(1920, 1080, 320);
        check(geometry.bytes() == 8294400);
        check(new Geometry(32768, 32768, 480).bytes() == 4294967296L);
        check(Geometry.axis(2399, 2400, 1200) == 1199);
        check(Geometry.axis(120, 600, 1200) == 240);
        check(Geometry.axis(0, 1, 1200) == 0);
        reject(() -> new Geometry(0, 1, 1));
        reject(() -> new Geometry(1, 2, -1));
        reject(() -> new Geometry(Integer.MAX_VALUE, Integer.MAX_VALUE, 1));
        reject(() -> Geometry.axis(-1, 10, 20));
        reject(() -> Geometry.axis(10, 10, 20));
        System.out.println("pass: geometry, stride-free byte counts and scaled touch axes");

        check(TouchPhase.parse("down") == TouchPhase.DOWN && TouchPhase.DOWN.touching);
        check(TouchPhase.parse("move") == TouchPhase.MOVE && TouchPhase.MOVE.touching);
        check(TouchPhase.parse("up") == TouchPhase.UP && !TouchPhase.UP.touching);
        check(TouchPhase.parse("cancel") == TouchPhase.CANCEL && !TouchPhase.CANCEL.touching);
        check(TouchPhase.FULL_PRESSURE > 0 && TouchPhase.FULL_PRESSURE <= 255);
        check(TouchPhase.CONTACT_SIZE > 0);
        reject(() -> TouchPhase.parse("hover"));
        reject(() -> TouchPhase.parse("DOWN"));
        System.out.println("pass: touch contacts carry pressure, lifts and cancels do not");

        LaunchTokens<String> tokens = new LaunchTokens<>();
        String ticket = tokens.issue(42, "browser", "view");
        reject(() -> tokens.take(ticket, 42, "browser"));
        reject(() -> tokens.take(ticket, 43, "editor"));
        check("view".equals(tokens.take(ticket, 43, "browser")));
        reject(() -> tokens.take(ticket, 43, "browser"));
        String cancelled = tokens.issue(42, "browser", "cancel");
        String other = tokens.issue(43, "editor", "other");
        tokens.close(42);
        reject(() -> tokens.take(cancelled, 44, "browser"));
        check("other".equals(tokens.take(other, 42, "editor")));
        String ignored = tokens.issue(42, "browser", "ignore");
        tokens.discard(ignored);
        reject(() -> tokens.take(ignored, 43, "browser"));
        LaunchTokens<Integer> flood = new LaunchTokens<>();
        String survivor = flood.issue(7, "browser", -1);
        String first = flood.issue(42, "browser", 0);
        String second = flood.issue(42, "browser", 1);
        for (int i = 2; i <= LaunchTokens.MAX_PER_SOURCE; i++) {
            flood.issue(42, "browser", i);
        }
        reject(() -> flood.take(first, 43, "browser"));
        check(flood.take(second, 43, "browser") == 1);
        check(flood.take(survivor, 43, "browser") == -1);
        System.out.println("pass: replay tickets check target, origin, lifetime, single use and a bound");

        FrameLease old = new FrameLease(Long.MAX_VALUE, 11);
        reject(() -> old.attach(10));
        old.attach(11);
        reject(() -> old.attach(11));
        check(old.publish() == 1);
        reject(old::publish);
        check(!old.release(17, 11, 1));
        check(!old.release(Long.MAX_VALUE, 11, 2));
        check(!old.release(Long.MAX_VALUE, 12, 1));
        check(old.retire() == Retirement.WAKE);
        check(old.retire() == Retirement.NONE);
        FrameLease resized = new FrameLease(Long.MAX_VALUE, 12);
        resized.attach(12);
        check(resized.publish() == 1);
        check(old.release(Long.MAX_VALUE, 11, 1));
        check(!old.release(Long.MAX_VALUE, 11, 1));
        check(old.publish() == 0);
        check(old.detach());
        check(old.retire() == Retirement.NONE);
        check(!old.detach());
        reject(() -> old.attach(11));
        check(!resized.detach());
        resized.attach(12);
        check(resized.publish() == 2);
        check(!resized.release(Long.MAX_VALUE, 12, 1));
        check(resized.release(Long.MAX_VALUE, 12, 2));
        check(!resized.detach());
        check(resized.retire() == Retirement.DESTROY);
        check(resized.retire() == Retirement.NONE);
        System.out.println("pass: resize, stale releases, disconnect, reattach and disposal");

        FrameLease abandoned = new FrameLease(42, 13);
        abandoned.attach(13);
        check(abandoned.publish() == 1);
        check(abandoned.retire() == Retirement.WAKE);
        check(abandoned.detach());
        check(!abandoned.release(42, 13, 1));
        check(abandoned.retire() == Retirement.NONE);
        System.out.println("pass: disconnect before release destroys a retired reader only once");

        FrameConnections<String> streams = new FrameConnections<>();
        check(streams.add("first") && streams.add("second"));
        check(!streams.add("first"));
        streams.remove("first");
        check(streams.close().equals(java.util.List.of("second")));
        check(streams.close().isEmpty());
        check(!streams.add("late"));
        System.out.println("pass: a closed session ends its frame streams and refuses new ones");

        Throwable denied = new SecurityException("Requires ADD_TRUSTED_DISPLAY permission");
        check("SecurityException".equals(Failure.kind(denied)));
        check("Requires ADD_TRUSTED_DISPLAY permission".equals(Failure.detail(denied, true)));
        check(Failure.detail(denied, false) == null);
        check(Failure.detail(new IllegalStateException(), true) == null);
        check(Failure.detail(new IllegalStateException(""), true) == null);
        System.out.println("pass: only a debuggable build sends the reason for a failure");
    }

    private static void reject(Runnable operation) {
        try {
            operation.run();
        } catch (IllegalArgumentException | IllegalStateException | ArithmeticException expected) {
            return;
        }
        throw new AssertionError("accepted invalid operation");
    }

    private static void check(boolean valid) {
        if (!valid) throw new AssertionError();
    }
}
