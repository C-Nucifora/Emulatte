package org.local.emulatte.guest;

import java.util.List;

/** Host-JVM tests for when a watch reads, what it announces and the settings it edits. */
final class A11yStreamTest {
    private static final String APP = "org.local.emulatte.guest";
    private static final String BRIDGE = APP + ".A11yBridge";
    private static final String OTHER = "com.example/.Reader";

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("schedule: the first read is immediate and happens once", () -> {
            A11ySchedule schedule = new A11ySchedule(1_000);
            equal(A11ySchedule.Work.READ, schedule.take(1_000));
            schedule.finished(1_010);
            equal(A11ySchedule.Work.NONE, schedule.take(9_999));
        });
        test("schedule: a burst becomes one read, 100 ms after the last one ended", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            // These arrive while the first read is still running.
            schedule.changed(10);
            schedule.changed(20);
            schedule.finished(50);
            schedule.changed(60);
            equal(A11ySchedule.Work.NONE, schedule.take(149));
            equal(A11ySchedule.Work.READ, schedule.take(150));
            schedule.finished(150);
            equal(A11ySchedule.Work.NONE, schedule.take(250));
        });
        test("schedule: a change after a quiet time does not wait", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0);
            schedule.changed(5_000);
            equal(5_000L, schedule.next());
            equal(A11ySchedule.Work.READ, schedule.take(5_000));
        });
        test("schedule: constant changes never exceed the rate", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            int reads = 0;
            for (int now = 0; now < 10_000; now++) {
                schedule.changed(now);
                if (schedule.take(now) != A11ySchedule.Work.NONE) {
                    reads++;
                    schedule.finished(now);
                }
            }
            equal(100, reads);
        });
        test("schedule: one full read follows once the screen settles", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0);
            schedule.changed(200);
            schedule.take(200);
            schedule.finished(210);
            schedule.changed(400);
            schedule.take(400);
            schedule.finished(410);
            equal(A11ySchedule.Work.NONE, schedule.take(899));
            equal(A11ySchedule.Work.REREAD, schedule.take(900));
            schedule.finished(910);
            equal(A11ySchedule.Work.NONE, schedule.take(9_999));
        });
        test("schedule: a request after an unlock is not a change", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0);
            schedule.request(1_000);
            equal(A11ySchedule.Work.READ, schedule.take(1_000));
            schedule.finished(1_000);
            equal(A11ySchedule.Work.NONE, schedule.take(9_999));
        });

        test("announce: changed text, with the priority of its region", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            equal(List.of(), announcements.update(tree(ids, live(1, "one", 1))));
            equal(List.of(), announcements.update(tree(ids, live(1, "one", 1))));
            equal(List.of(new A11yAnnouncements.Announcement("two", false)),
                    announcements.update(tree(ids, live(1, "two", 1))));
            equal(List.of(new A11yAnnouncements.Announcement("three", true)),
                    announcements.update(tree(ids, live(1, "three", 2))));
            equal(List.of(), announcements.update(tree(ids, live(1, "", 2))));
        });
        test("announce: a new message in a known window, but not after a reset", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            announcements.update(tree(ids, A11yTreeTest.text(9, "page")));
            equal(1, announcements.update(tree(ids, live(1, "Saved", 1))).size());
            announcements.reset();
            equal(List.of(), announcements.update(tree(ids, live(1, "Again", 1))));
        });
        test("announce: a region reads its children, except passwords and other regions", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            announcements.update(tree(ids));
            A11yNode region = live(1, null, 1);
            A11yNode secret = A11yTreeTest.text(3, "hunt");
            secret.password = true;
            region.children.addAll(List.of(A11yTreeTest.text(2, "a"), secret,
                    A11yTreeTest.text(4, "b"), live(5, "c", 2)));
            equal(List.of(new A11yAnnouncements.Announcement("a b", false),
                    new A11yAnnouncements.Announcement("c", true)),
                    announcements.update(tree(ids, region)));
        });
        test("announce: a password region says nothing", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            announcements.update(tree(ids));
            A11yNode secret = live(1, "hunt", 2);
            secret.password = true;
            equal(List.of(), announcements.update(tree(ids, secret)));
            A11yNode revealed = live(1, "hunter2", 2);
            revealed.state = "Ends in er2";
            equal(List.of(), announcements.update(tree(ids, revealed)));
        });
        test("announce: a hidden password cannot promote a child into a live region", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            announcements.update(tree(ids));
            A11yNode region = live(1, null, 1);
            A11yNode secret = A11yTreeTest.view(2);
            secret.visible = false;
            secret.right = secret.bottom = 0;
            secret.password = true;
            secret.children.add(A11yTreeTest.text(3, "hunt"));
            region.children.addAll(List.of(secret, A11yTreeTest.text(4, "Saved")));
            A11yTree.Snapshot snapshot = tree(ids, region);
            equal(List.of(new A11yAnnouncements.Announcement("Saved", false)),
                    announcements.update(snapshot));
            check(!A11yJson.body(snapshot).contains("hunt"));
        });
        test("announce: the event is escaped and complete", () -> {
            equal("{\"v\":1,\"ok\":true,\"event\":\"announce\",\"text\":\"a\\\"b\","
                    + "\"priority\":\"high\"}",
                    A11yJson.announce(new A11yAnnouncements.Announcement("a\"b", true)));
        });

        test("settings: other services keep their entries and order", () -> {
            String list = A11yServiceList.add(OTHER + ":com.b/com.b.C", APP, BRIDGE);
            equal(OTHER + ":com.b/com.b.C:" + APP + "/" + BRIDGE, list);
            equal(list, A11yServiceList.add(list, APP, BRIDGE));
            equal(OTHER + ":com.b/com.b.C", A11yServiceList.remove(list, APP, BRIDGE));
        });
        test("settings: an empty list is null, before and after", () -> {
            for (String empty : new String[] {null, "", ":"}) {
                String list = A11yServiceList.add(empty, APP, BRIDGE);
                equal(APP + "/" + BRIDGE, list);
                equal(null, A11yServiceList.remove(list, APP, BRIDGE));
                check(!A11yServiceList.contains(empty, APP, BRIDGE));
            }
        });
        test("settings: the short form counts, a similar name does not", () -> {
            String shortForm = APP + "/.A11yBridge";
            check(A11yServiceList.contains(OTHER + ":" + shortForm, APP, BRIDGE));
            equal(OTHER, A11yServiceList.remove(shortForm + ":" + OTHER, APP, BRIDGE));
            check(!A11yServiceList.contains(shortForm + "2", APP, BRIDGE));
            check(!A11yServiceList.contains("com.example/.A11yBridge", APP, BRIDGE));
        });

        test("consent survives a lost socket when the entry is still listed", () -> {
            A11yConsent original = A11yConsent.fresh();
            String revision = original.revision().toString();
            A11yConsent active = original.begin(revision.toUpperCase(java.util.Locale.ROOT));
            equal(original, active.finish(true));
            equal(original, original.finish(false));
            equal(active, active.finish(true).begin(revision));
        });
        test("Settings removal blocks stale opens even if the event was lost", () -> {
            A11yConsent first = A11yConsent.fresh();
            String previous = first.revision().toString();
            A11yConsent revoked = first.begin(previous).finish(false);
            check(revoked.revoked() && !revoked.active());
            equal(first.instance(), revoked.instance());
            equal(revoked, revoked.finish(false));
            try {
                revoked.begin(previous);
                throw new AssertionError("reused a revoked grant");
            } catch (RequestException e) {
                equal("revoked", e.getCode());
            }
            A11yConsent allowed = revoked.begin(revoked.revision().toString());
            check(allowed.active() && !allowed.revoked());
        });
        test("consent: a normal close saves, then removes the entry, and keeps the revision", () -> {
            A11yConsent original = A11yConsent.fresh();
            FakeDevice device = new FakeDevice(false);
            A11yConsent closed = original.begin(original.revision().toString()).close(device);
            equal(original, closed);
            equal(List.of("save", "remove"), device.steps);
            check(!device.listed);
        });
        test("consent: turning the service off while a close is saving revokes it", () -> {
            A11yConsent original = A11yConsent.fresh();
            String previous = original.revision().toString();
            FakeDevice device = new FakeDevice(true);
            A11yConsent closed = original.begin(previous).close(device);
            check(closed.revoked() && !closed.active());
            equal(closed, device.saved);
            // The Mac still holds the old revision when it reconnects or Android restarts.
            try {
                device.saved.finish(false).begin(previous);
                throw new AssertionError("turned the service on again");
            } catch (RequestException e) {
                equal("revoked", e.getCode());
            }
        });
        test("consent: an entry that is gone before the close is revoked once", () -> {
            A11yConsent original = A11yConsent.fresh();
            FakeDevice device = new FakeDevice(false);
            device.listed = false;
            A11yConsent closed = original.begin(original.revision().toString()).close(device);
            check(closed.revoked());
            equal(List.of("save"), device.steps);
            equal(closed, closed.close(device));
        });
        test("consent: cleanup without a session never changes the revision", () -> {
            for (boolean turnedOff : new boolean[] {false, true}) {
                A11yConsent idle = A11yConsent.fresh();
                FakeDevice device = new FakeDevice(turnedOff);
                equal(idle, idle.close(device));
                equal(idle, device.saved);
                check(!device.listed);
            }
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    /** Android's list and the saved consent. The user can turn the service off during a save. */
    private static final class FakeDevice implements A11yConsent.Device {
        final List<String> steps = new java.util.ArrayList<>();
        boolean listed = true;
        A11yConsent saved;
        private final boolean mOffDuringSave;

        FakeDevice(boolean offDuringSave) {
            mOffDuringSave = offDuringSave;
        }

        @Override
        public boolean listed() {
            return listed;
        }

        @Override
        public void save(A11yConsent consent) {
            steps.add("save");
            saved = consent;
            if (mOffDuringSave) {
                listed = false;
            }
        }

        @Override
        public boolean remove() {
            steps.add("remove");
            boolean removed = listed;
            listed = false;
            return removed;
        }
    }

    private static A11yNode live(long id, String text, int live) {
        A11yNode node = A11yTreeTest.text(id, text);
        node.live = live;
        return node;
    }

    private static A11yTree.Snapshot tree(A11yIds ids, A11yNode... views) {
        return A11yTree.build(List.of(A11yTreeTest.window(views)), ids, false);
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
            System.out.println("FAIL " + name + ": " + t);
        }
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError("line "
                    + new Throwable().getStackTrace()[1].getLineNumber());
        }
    }

    private static void equal(Object expected, Object actual) {
        if (!java.util.Objects.equals(expected, actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
