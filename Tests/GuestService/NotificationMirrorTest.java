package org.local.emulatte.guest;

/** Host-JVM regression tests for NotificationMirror. Run them with run.sh. */
final class NotificationMirrorTest {
    private static final int PUBLIC = NotificationMirror.VISIBILITY_PUBLIC;
    private static final int PRIVATE = 0;
    private static final int SECRET = -1;
    private static final int UNSET = NotificationMirror.VISIBILITY_NO_OVERRIDE;
    private static final int NONE = NotificationMirror.IMPORTANCE_NONE;
    private static final int DEFAULT = 3;
    /** Later than any unlock, but refused while locked. */
    private static final long FRESH = Long.MAX_VALUE - 1;

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("eligible: only public alerts that may leave the device", () -> {
            check(NotificationMirror.shareable(PUBLIC, 0));
            check(NotificationMirror.shareable(PUBLIC, ~NotificationMirror.FLAG_LOCAL_ONLY));
            check(!NotificationMirror.shareable(PRIVATE, 0));
            check(!NotificationMirror.shareable(SECRET, 0));
            check(!NotificationMirror.shareable(PUBLIC, NotificationMirror.FLAG_LOCAL_ONLY));
        });
        test("eligible: channel and override must both allow public content", () -> {
            for (int channel : new int[] {PUBLIC, UNSET, PRIVATE, SECRET}) {
                for (int override : new int[] {PUBLIC, UNSET, PRIVATE, SECRET}) {
                    boolean hidden = channel == PRIVATE || channel == SECRET
                            || override == PRIVATE || override == SECRET;
                    check(hidden != NotificationMirror.visible(
                            false, false, DEFAULT, DEFAULT, channel, override));
                }
            }
        });
        test("eligible: suspended, sensitive and blocked alerts are hidden", () -> {
            check(!NotificationMirror.visible(true, false, DEFAULT, DEFAULT, UNSET, UNSET));
            check(!NotificationMirror.visible(false, true, DEFAULT, DEFAULT, UNSET, UNSET));
            check(!NotificationMirror.visible(false, false, NONE, DEFAULT, UNSET, UNSET));
            check(!NotificationMirror.visible(false, false, DEFAULT, NONE, UNSET, UNSET));
        });

        test("remove: a sent alert is retracted once, before new posts", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            mirror.update("b", post(FRESH));
            mirror.update("a", null);
            mirror.update("a", null);
            removed(mirror, "id-a");
            check(mirror.next(1).key().equals("b"));
        });
        test("remove: an unsent alert leaves no trace", () -> {
            NotificationMirror mirror = unlocked();
            mirror.update("a", post(FRESH));
            mirror.update("a", null);
            idle(mirror);
        });
        test("update: the ID is reused until the alert is retracted", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            mirror.update("a", post(FRESH));
            check(mirror.next(1).id().equals("id-a"));
            mirror.update("a", null);
            removed(mirror, "id-a");
            mirror.update("a", post(FRESH));
            check(mirror.next(1).id() == null);
        });
        test("send: a removal, update or ranking change in flight wins", () -> {
            NotificationMirror mirror = unlocked();
            NotificationMirror.Post first = post(FRESH);
            mirror.update("a", first);
            mirror.update("a", null);
            check(!mirror.commit("a", first, "id-a", true));

            NotificationMirror.Post second = post(FRESH);
            mirror.update("a", first);
            mirror.update("a", second);
            check(!mirror.commit("a", first, "id-a", true));

            mirror.rankingChanged();
            check(!mirror.commit("a", second, "id-a", true));
            mirror.refresh();
            check(mirror.commit("a", second, "id-a", true));
        });
        test("send: an update that is no longer allowed retracts the sent alert", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            NotificationMirror.Post update = post(FRESH);
            mirror.update("a", update);
            check(!mirror.commit("a", update, "id-a", false));
            removed(mirror, "id-a");
            idle(mirror);
        });
        test("ranking: sent alerts are offered for another check once", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            check(mirror.refresh().length == 0);
            mirror.rankingChanged();
            check(String.join(",", mirror.refresh()).equals("a"));
            check(mirror.refresh().length == 0);
            mirror.retract("a");
            removed(mirror, "id-a");
        });
        test("lock: sent alerts are retracted and nothing is accepted until unlock", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            NotificationMirror.Post pending = post(FRESH);
            mirror.update("b", pending);
            mirror.reset(false);
            check(!mirror.commit("b", pending, "id-b", true));
            check(!mirror.accepts(FRESH));
            mirror.update("c", post(FRESH));
            removed(mirror, "id-a");
            idle(mirror);

            mirror.reset(true);
            mirror.update("old", post(0));
            idle(mirror);
            send(mirror, "new", "id-new");
        });
        test("disconnect: everything is dropped and later alerts are refused", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            send(mirror, "b", "id-b");
            mirror.update("a", null);
            NotificationMirror.Post pending = post(FRESH);
            mirror.update("c", pending);
            mirror.disconnect();
            check(mirror.disconnected());
            check(!mirror.commit("c", pending, "id-c", true));
            mirror.reset(true);
            check(!mirror.accepts(FRESH));
            mirror.update("d", post(FRESH));
            idle(mirror);
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    private static NotificationMirror unlocked() {
        NotificationMirror mirror = new NotificationMirror();
        mirror.reset(true);
        return mirror;
    }

    private static NotificationMirror.Post post(long time) {
        return new NotificationMirror.Post(time, "app", "title", "text");
    }

    private static void send(NotificationMirror mirror, String key, String id)
            throws InterruptedException {
        mirror.update(key, post(FRESH));
        NotificationMirror.Next next = mirror.next(1);
        check(next.key().equals(key) && next.id() == null);
        check(mirror.commit(key, next.post(), id, true));
    }

    private static void removed(NotificationMirror mirror, String id) throws InterruptedException {
        NotificationMirror.Next next = mirror.next(1);
        check(next.post() == null && next.id().equals(id));
    }

    private static void idle(NotificationMirror mirror) throws InterruptedException {
        check(mirror.next(1) == null);
    }

    private interface Body {
        void run() throws Exception;
    }

    private static void test(String name, Body body) {
        sRun++;
        try {
            body.run();
            System.out.println("ok   " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL " + name);
            t.printStackTrace(System.out);
        }
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }
}
