package org.local.emulatte.guest;

import java.util.List;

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

    private static long sNow;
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

        test("actions: malformed tokens are refused without echoing them", () -> {
            for (Object bad : new Object[] {null, 123, "", "private tag", "1-2-3-4-5"}) {
                try {
                    NotificationMirror.token(bad);
                    throw new AssertionError("accepted malformed token");
                } catch (RequestException e) {
                    equal("refused", e.getCode());
                    equal("Invalid notification id.", e.getMessage());
                }
            }
        });
        test("actions: only the issuing watch can resolve an active post", () -> {
            String id = NotificationMirror.token(java.util.UUID.randomUUID().toString());
            String key = "app|123|private tag";
            NotificationMirror mirror = unlocked();
            check(mirror.find(id) == null);
            send(mirror, key, id);
            check(unlocked().find(id) == null);
            check(mirror.find(key) == null);
            check(mirror.find(java.util.UUID.randomUUID().toString()) == null);
            equal(key, mirror.find(id).key());
            equal("app", mirror.find(id).packageName());
            NotificationMirror.Post update = post(FRESH - 1);
            mirror.update(key, update);
            check(mirror.commit(key, update, id, true));
            check(mirror.find(id).time() == FRESH - 1);
            mirror.update(key, null);
            check(mirror.find(id) == null);
            removed(mirror, id);
            send(mirror, key, "new");
            check(mirror.find(id) == null);
            mirror.reset(false);
            check(mirror.find("new") == null);
            mirror.reset(true);
            removed(mirror, "new");
            send(mirror, key, id);
            mirror.disconnect();
            check(mirror.find(id) == null);
        });

        test("actions: a summary stays while its group holds alerts the Mac never saw", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "summary", "id-s");
            var summary = mirror.find("id-s");
            var hidden = new NotificationMirror.Target("private child", "app", FRESH);
            check(mirror.mayCancel(summary, List.of(summary)));
            check(!mirror.mayCancel(summary, List.of(summary, hidden)));
            send(mirror, "public child", "id-c");
            var child = mirror.find("id-c");
            check(mirror.mayCancel(summary, List.of(summary, child)));
            check(!mirror.mayCancel(summary, List.of(summary, child, hidden)));
            // The summary moved while Android was listing its old group.
            check(!mirror.mayCancel(summary, List.of(child)));
            check(!mirror.mayCancel(summary, List.of()));
            mirror.reset(false);
            check(!mirror.mayCancel(summary, List.of(summary)));
        });
        test("actions: a summary waits for a replacement with the same child key", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "summary", "id-s");
            var first = post(FRESH - 1);
            mirror.update("child", first);
            check(mirror.commit("child", first, "id-c", true));
            var summary = mirror.find("id-s");
            var old = mirror.find("id-c");
            var replacement = new NotificationMirror.Target("child", "app", FRESH);
            // Android can list the new group before the listener gets the post.
            check(!mirror.mayCancel(summary, List.of(summary, replacement)));
            var update = post(replacement.time());
            mirror.update("child", update);
            check(!mirror.mayCancel(summary, List.of(summary, old)));
            check(mirror.commit("child", update, "id-c", true));
            check(mirror.mayCancel(summary, List.of(summary, replacement)));
            check(!mirror.mayCancel(summary, List.of(summary, old)));
            var otherApp = new NotificationMirror.Target("child", "other", FRESH);
            check(!mirror.mayCancel(summary, List.of(summary, otherApp)));
            // Two updates can share a millisecond. Wait for the pending one.
            var sameTime = post(FRESH);
            mirror.update("child", sameTime);
            check(!mirror.mayCancel(summary, List.of(summary, replacement)));
            check(mirror.commit("child", sameTime, "id-c", true));
            check(mirror.mayCancel(summary, List.of(summary, replacement)));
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

            mirror.rankingChanged(key -> true);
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
            mirror.rankingChanged(key -> true);
            var reviews = mirror.refresh();
            check(reviews.length == 1 && reviews[0].key().equals("a"));
            check(mirror.refresh().length == 0);
            mirror.retract(reviews[0]);
            removed(mirror, "id-a");
        });
        test("ranking: restoring visibility cannot replay a hidden queued post", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            mirror.update("a", post(FRESH));
            mirror.update("b", post(FRESH));
            mirror.rankingChanged(key -> true);
            for (var review : mirror.refresh()) {
                mirror.retract(review);
            }
            removed(mirror, "id-a");
            mirror.rankingChanged(key -> true);
            mirror.refresh();
            idle(mirror);
        });
        test("ranking: a slow watch cannot skip a hidden interval", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a", "id-a");
            NotificationMirror.Post pending = post(FRESH);
            mirror.update("a", pending);
            mirror.update("b", post(FRESH));
            mirror.update("c", post(FRESH));
            mirror.rankingChanged(key -> key.equals("c"));
            mirror.rankingChanged(key -> true);
            mirror.refresh();
            check(!mirror.commit("a", pending, "id-a", true));
            removed(mirror, "id-a");
            check(mirror.next(1).key().equals("c"));
            mirror.update("c", null);
            idle(mirror);
            send(mirror, "a", "new-id");
        });
        test("ranking: a new public post survives an older visibility check", () -> {
            NotificationMirror mirror = unlocked();
            mirror.update("a", post(FRESH));
            mirror.rankingChanged(key -> true);
            var review = mirror.refresh()[0];
            NotificationMirror.Post fresh = post(FRESH);
            mirror.update("a", fresh);
            mirror.retract(review);
            check(mirror.next(1).post() == fresh);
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
        test("lock: a late check clears only watches active when it began", () -> {
            NotificationMirror first = unlocked();
            NotificationMirror second = unlocked();
            send(first, "a", "first");
            send(second, "a", "second");
            long check = NotificationMirror.beforeLockCheck();
            first.reset(true);
            removed(first, "first");
            send(first, "a", "fresh");
            first.pause(check);
            second.pause(check);
            removed(second, "second");
            check(!second.accepts(FRESH));
            idle(first);
            first.update("a", null);
            removed(first, "fresh");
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
            check(!mirror.reset(true));
            check(!mirror.accepts(FRESH));
            mirror.update("d", post(FRESH));
            idle(mirror);
        });

        test("limit: one app cannot use up the alerts, sent or waiting", () -> {
            NotificationMirror mirror = unlocked();
            send(mirror, "a0", "id-a0");
            for (int i = 1; i < GuestLimits.ALERTS_PER_APP; i++) {
                mirror.update("a" + i, post(FRESH));
            }
            mirror.update("extra", post(FRESH));
            mirror.update("other", from("other"));
            mirror.update("a0", post(FRESH));
            // Everything but a0, which was already sent, and the extra one.
            check(drain(mirror).equals(GuestLimits.ALERTS_PER_APP + " alerts, other"));

            mirror.update("a1", null);
            mirror.next(1);
            mirror.update("extra", post(FRESH));
            check(drain(mirror).equals("1 alerts, extra"));
        });
        test("limit: the total is bounded across apps", () -> {
            NotificationMirror mirror = unlocked();
            for (int i = 0; i < GuestLimits.ALERTS + 1; i++) {
                mirror.update("key" + i, from("app" + i));
            }
            check(drain(mirror).startsWith(GuestLimits.ALERTS + " alerts"));
        });
        test("rate: a burst passes, then the newest versions wait their turn", () -> {
            sNow = 0;
            NotificationMirror mirror = new NotificationMirror(() -> sNow);
            mirror.reset(true);
            for (int i = 0; i < GuestLimits.ALERT_BURST; i++) {
                send(mirror, "a" + i, "id-" + i);
            }
            mirror.update("a0", post(FRESH));
            NotificationMirror.Post latest = post(FRESH);
            mirror.update("a0", latest);
            idle(mirror);
            // Another app is not held up.
            mirror.update("b", from("other"));
            NotificationMirror.Next next = mirror.next(1);
            check(next.key().equals("b") && mirror.commit("b", next.post(), "id-b", true));
            // Neither is taking an alert back.
            mirror.update("a1", null);
            removed(mirror, "id-1");

            sNow += GuestLimits.ALERT_INTERVAL_MILLIS;
            next = mirror.next(1);
            check(next.post() == latest && next.id().equals("id-0"));
            check(mirror.commit("a0", latest, "id-0", true));
            mirror.update("a2", post(FRESH));
            idle(mirror);
        });
        test("text: controls and direction overrides are removed", () -> {
            equal("System Settings", NotificationMirror.clean(
                    "\u202eSystem\nSet\u0007tings\u2069\uf8ff", 99, false));
            equal("One\nTwo\nThree Four", NotificationMirror.clean(
                    "One\r\nTwo\u2028Three\tFour", 99, true));
            String joined = "\u0645\u06cc\u200c\u062e\u0648\u0627\u0647\u0645 \ud83d\udc69\u200d\ud83d\udc67";
            equal(joined, NotificationMirror.clean(joined, 99, false));
        });
        test("text: long text is cut between characters", () -> {
            equal("x".repeat(GuestLimits.ALERT_TEXT), NotificationMirror.clean(
                    "x".repeat(100_000), GuestLimits.ALERT_TEXT, true));
            equal("ab", NotificationMirror.clean("ab\ud83d\ude00", 3, false));
            equal("a", NotificationMirror.clean("ae\u0301\u0302", 3, false));
            equal("", NotificationMirror.clean("\u202e".repeat(100_000), 3, false));
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    private static NotificationMirror unlocked() {
        NotificationMirror mirror = new NotificationMirror(() -> sNow);
        mirror.reset(true);
        return mirror;
    }

    private static NotificationMirror.Post post(long time) {
        return new NotificationMirror.Post(time, "app", "title", "text");
    }

    private static NotificationMirror.Post from(String app) {
        return new NotificationMirror.Post(FRESH, app, "title", "text");
    }

    /** Sends whatever is due and reports how many alerts went out and the last one's key. */
    private static String drain(NotificationMirror mirror) throws InterruptedException {
        java.util.Set<String> keys = new java.util.LinkedHashSet<>();
        while (true) {
            // Skip ahead so the rate limit never holds anything back here.
            sNow += GuestLimits.ALERT_BURST * GuestLimits.ALERT_INTERVAL_MILLIS;
            NotificationMirror.Next next = mirror.next(1);
            if (next == null) {
                break;
            }
            keys.remove(next.key());
            keys.add(next.key());
            check(mirror.commit(next.key(), next.post(), next.key(), true));
        }
        keys.remove("a0");
        return keys.size() + " alerts, " + (keys.isEmpty() ? "" : keys.toArray()[keys.size() - 1]);
    }

    private static void equal(String expected, String actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected <" + expected + "> but got <" + actual + ">");
        }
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
