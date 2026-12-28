package org.local.emulatte.guest;

import java.io.IOException;
import java.util.ArrayList;
import java.util.List;

/** Host-JVM tests for when a watch reads, what it announces and the settings it edits. */
final class A11yStreamTest {
    private static final String APP = "org.local.emulatte.guest";
    private static final String BRIDGE = APP + ".A11yBridge";
    private static final String OTHER = "com.example/.Reader";

    private static int sRun;
    private static int sFailed;

    private static List<A11yAnnouncements.Announcement> update(A11yAnnouncements announcements,
            A11yTree.Snapshot snapshot) throws IOException {
        List<A11yAnnouncements.Announcement> sent = new ArrayList<>();
        announcements.send(snapshot, sent::add);
        return sent;
    }

    public static void main(String[] args) {
        test("schedule: the first read is immediate and happens once", () -> {
            A11ySchedule schedule = new A11ySchedule(1_000);
            equal(A11ySchedule.Work.READ, schedule.take(1_000));
            schedule.finished(1_010, 0);
            equal(A11ySchedule.Work.NONE, schedule.take(9_999));
        });
        test("schedule: a burst becomes one read, 100 ms after the last one ended", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            // These arrive while the first read is still running.
            schedule.changed(10);
            schedule.changed(20);
            schedule.finished(50, 0);
            schedule.changed(60);
            equal(A11ySchedule.Work.NONE, schedule.take(149));
            equal(A11ySchedule.Work.READ, schedule.take(150));
            schedule.finished(150, 0);
            equal(A11ySchedule.Work.NONE, schedule.take(250));
        });
        test("schedule: a change after a quiet time does not wait", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0, 0);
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
                    schedule.finished(now, 0);
                }
            }
            equal(100, reads);
        });
        test("schedule: a screen that is slow to read gets as much rest as work, up to a second", () -> {
            for (int took : new int[] {0, 40, 100, 101, 1_000, 7_000}) {
                A11ySchedule schedule = new A11ySchedule(0);
                long now = 0;
                long reading = 0;
                long ended = -1;
                // Something changes every millisecond, also during each read.
                while (now < 100_000) {
                    schedule.changed(now);
                    if (schedule.take(now) == A11ySchedule.Work.NONE) {
                        now++;
                        continue;
                    }
                    if (ended >= 0) {
                        equal(Math.max(100L, Math.min(1_000, took)), now - ended);
                    }
                    now += took;
                    reading += took;
                    schedule.changed(now);
                    schedule.finished(now, took);
                    ended = now;
                }
                check(took > 1_000 || reading * 2 <= now + took);
            }
        });
        test("schedule: requests and clicks from another watch keep the full rest", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(1_000, 1_000);
            schedule.request(1_001);
            equal(2_000L, schedule.next());
            schedule.clicked(1_002, false);
            equal(2_000L, schedule.next());
            equal(A11ySchedule.Work.REREAD, schedule.take(2_000));
            // A quick or a failed read afterwards goes back to the short wait.
            schedule.finished(2_010, 10);
            schedule.changed(2_011);
            equal(2_110L, schedule.next());
        });
        test("schedule: an expired edit restores the original deadline", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(700, 700);
            schedule.changed(710);
            boolean[] current = {true};
            schedule.committed(() -> current[0]);
            equal(800L, schedule.next());
            current[0] = false;
            equal(A11ySchedule.Work.NONE, schedule.take(800));
            equal(1_400L, schedule.next());
            equal(A11ySchedule.Work.REREAD, schedule.take(1_400));
        });
        test("schedule: later commits share a fresh read after normal rest", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.laterCommit(() -> true);
            schedule.finished(700, 700);
            schedule.laterCommit(() -> true);
            equal(false, schedule.actionPending());
            equal(1_400L, schedule.next());
            equal(A11ySchedule.Work.NONE, schedule.take(1_399));
            equal(A11ySchedule.Work.EDIT, schedule.take(1_400));
            equal(true, schedule.actionPending());
            schedule.laterCommit(() -> true);
            equal(true, schedule.takeAction().getAsBoolean());
            equal(Long.MAX_VALUE, schedule.next());
            schedule.laterCommit(() -> true);
            schedule.clearingCache();
            schedule.startingFresh();
            equal(Long.MAX_VALUE, schedule.next());
        });
        test("schedule: a cache clear covers only earlier confirmations", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.laterCommit(() -> true);
            schedule.clearingCache();
            // A lost reservation cannot consume the pending edit.
            equal(0L, schedule.next());
            schedule.clearingCache();
            schedule.laterCommit(() -> true);
            schedule.startingFresh();
            schedule.finished(700, 700);
            equal(1_400L, schedule.next());
            equal(false, schedule.actionPending());
            equal(A11ySchedule.Work.EDIT, schedule.take(1_400));
            equal(true, schedule.takeAction().getAsBoolean());
            equal(Long.MAX_VALUE, schedule.next());
        });
        test("schedule: a stale later commit leaves unrelated work alone", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(700, 700);
            boolean[] live = {true};
            schedule.laterCommit(() -> live[0]);
            live[0] = false;
            equal(Long.MAX_VALUE, schedule.next());
            schedule.laterCommit(() -> true);
            schedule.clicked(750);
            equal(800L, schedule.next());
            equal(A11ySchedule.Work.REREAD, schedule.take(800));
            equal(true, schedule.takeAction().getAsBoolean());
            schedule.clearingCache();
            schedule.startingFresh();
            equal(1_400L, schedule.next());
            equal(A11ySchedule.Work.REREAD, schedule.take(1_400));
            equal(false, schedule.actionPending());
        });
        test("schedule: animation cannot postpone the post click reread", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0, 0);
            schedule.clicked(10);
            equal(A11ySchedule.Work.REREAD, schedule.take(100));
            schedule.finished(100, 0);
            schedule.changed(400);
            equal(A11ySchedule.Work.READ, schedule.take(400));
            schedule.finished(400, 0);
            equal(A11ySchedule.Work.REREAD, schedule.take(510));
            equal(900L, schedule.next());
        });
        test("schedule: one full read follows once the screen settles", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0, 0);
            schedule.changed(200);
            schedule.take(200);
            schedule.finished(210, 0);
            schedule.changed(400);
            schedule.take(400);
            schedule.finished(410, 0);
            equal(A11ySchedule.Work.NONE, schedule.take(899));
            equal(A11ySchedule.Work.REREAD, schedule.take(900));
            schedule.finished(910, 0);
            equal(A11ySchedule.Work.NONE, schedule.take(9_999));
        });
        test("schedule: a request after an unlock is not a change", () -> {
            A11ySchedule schedule = new A11ySchedule(0);
            schedule.take(0);
            schedule.finished(0, 0);
            schedule.request(1_000);
            equal(A11ySchedule.Work.READ, schedule.take(1_000));
            schedule.finished(1_000, 0);
            equal(A11ySchedule.Work.NONE, schedule.take(9_999));
        });

        test("announce: retry only unsent messages after an editor change", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            update(announcements, tree(ids));
            A11yTree.Snapshot snapshot = tree(ids, live(1, "one", 1), live(2, "two", 2));
            A11yRead read = new A11yRead(7);
            announcements.send(snapshot, message -> {
                if (!read.current()) {
                    return false;
                }
                A11yEditor.start(7, 0x81);
                return true;
            });
            equal(List.of(new A11yAnnouncements.Announcement("two", true)),
                    update(announcements, snapshot));
            A11yEditor.current().finish();
        });
        test("announce: changed text, with the priority of its region", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            equal(List.of(), update(announcements, tree(ids, live(1, "one", 1))));
            equal(List.of(), update(announcements, tree(ids, live(1, "one", 1))));
            equal(List.of(new A11yAnnouncements.Announcement("two", false)),
                    update(announcements, tree(ids, live(1, "two", 1))));
            equal(List.of(new A11yAnnouncements.Announcement("three", true)),
                    update(announcements, tree(ids, live(1, "three", 2))));
            equal(List.of(), update(announcements, tree(ids, live(1, "", 2))));
        });
        test("announce: a new message in a known window, but not after a reset", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            update(announcements, tree(ids, A11yTreeTest.text(9, "page")));
            equal(1, update(announcements, tree(ids, live(1, "Saved", 1))).size());
            announcements.reset();
            equal(List.of(), update(announcements, tree(ids, live(1, "Again", 1))));
        });
        test("announce: speech stays at 4 KiB when its element holds more", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            update(announcements, tree(ids));
            String value = "a" + "😀".repeat(2_000);
            A11yTree.Snapshot snapshot = tree(ids, live(1, value, 1));
            equal(value, snapshot.nodes().get(1).value);
            equal("a" + "😀".repeat(1_023), update(announcements, snapshot).get(0).text());
        });
        test("announce: a region reads its children, except passwords and other regions", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            update(announcements, tree(ids));
            A11yNode region = live(1, null, 1);
            A11yNode secret = A11yTreeTest.text(3, "hunt");
            secret.password = true;
            region.children.addAll(List.of(A11yTreeTest.text(2, "a"), secret,
                    A11yTreeTest.text(4, "b"), live(5, "c", 2)));
            equal(List.of(new A11yAnnouncements.Announcement("a b", false),
                    new A11yAnnouncements.Announcement("c", true)),
                    update(announcements, tree(ids, region)));
        });
        test("announce: a password region says nothing", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            update(announcements, tree(ids));
            A11yNode secret = live(1, "hunt", 2);
            secret.password = true;
            equal(List.of(), update(announcements, tree(ids, secret)));
            A11yNode revealed = live(1, "hunter2", 2);
            revealed.state = "Ends in er2";
            equal(List.of(), update(announcements, tree(ids, revealed)));
        });
        test("announce: a hidden password cannot promote a child into a live region", () -> {
            A11yAnnouncements announcements = new A11yAnnouncements();
            A11yIds ids = new A11yIds();
            update(announcements, tree(ids));
            A11yNode region = live(1, null, 1);
            A11yNode secret = A11yTreeTest.view(2);
            secret.visible = false;
            secret.right = secret.bottom = 0;
            secret.password = true;
            secret.children.add(A11yTreeTest.text(3, "hunt"));
            region.children.addAll(List.of(secret, A11yTreeTest.text(4, "Saved")));
            A11yTree.Snapshot snapshot = tree(ids, region);
            equal(List.of(new A11yAnnouncements.Announcement("Saved", false)),
                    update(announcements, snapshot));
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
        test("status: distinguish idle and opening from a live Android removal", () -> {
            A11yConsent first = A11yConsent.fresh();
            equal(first, first.status(false, false));
            A11yConsent active = first.begin(first.revision().toString());
            equal(active, active.status(false, false)); // Not listed yet during enable.
            equal(active, active.status(true, true));
            A11yConsent revoked = active.status(false, true);
            check(revoked.revoked() && !revoked.active() && refuses(revoked, first));
            equal(revoked, revoked.status(true, false)); // A stale list cannot revive it.
            equal(revoked, revoked.status(false, false));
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
        test("consent: a live check saves a removal before a stale write restores it", () -> {
            A11yConsent original = A11yConsent.fresh();
            for (String others : new String[] {null, OTHER}) {
                FakeDevice device = new FakeDevice(original, others);
                device.open(original);
                check(device.saved.checkListed(device.listed(), device::save));
                equal(List.of(), device.steps);
                device.turnOff();
                check(!device.saved.checkListed(device.listed(), device::save));
                A11yConsent revoked = device.saved;
                check(refuses(revoked, original));
                equal(List.of("save"), device.steps);

                device.turnOn();
                check(!device.saved.checkListed(device.listed(), device::save));
                equal(List.of("save"), device.steps);
                device.restart();
                equal(revoked, device.close());
                equal(others, device.services);
                check(refuses(device.saved, original));
            }
        });
        test("consent: a normal close keeps the revision and other services", () -> {
            for (String others : new String[] {null, OTHER}) {
                A11yConsent original = A11yConsent.fresh();
                FakeDevice device = new FakeDevice(original, others);
                // The Mac reconnects with the same revision after a lost socket or an unbind.
                for (int session = 0; session < 3; session++) {
                    device.open(original);
                    check(device.listed() && device.saved.active());
                    equal(original, device.close());
                    equal(original, device.saved);
                    equal(others, device.services);
                }
                equal(List.of("remove", "save", "remove", "save", "remove", "save"), device.steps);
            }
        });
        test("consent: Settings removes the bridge between the read and the write", () -> {
            for (String others : new String[] {null, OTHER}) {
                A11yConsent original = A11yConsent.fresh();
                FakeDevice device = new FakeDevice(original, others);
                device.open(original);
                device.offDuringWrite = true;
                check(refuses(device.close(), original));
                equal(others, device.services);
                check(refuses(device.saved, original));
            }
        });
        test("consent: an unverified removal cannot keep the revision", () -> {
            String list = A11yServiceList.add(OTHER, APP, BRIDGE);
            for (boolean changed : new boolean[] {false, true}) {
                String[] value = {list};
                int[] generation = {0};
                check(!A11yServiceList.disable(APP, BRIDGE, () -> generation[0], () -> value[0],
                        others -> {
                            generation[0]++;
                            value[0] = changed ? list : others;
                            return changed;
                        }, () -> { throw new AssertionError(); }));
            }
            String[] value = {list};
            check(!A11yServiceList.disable(APP, BRIDGE, () -> null, () -> value[0], others -> {
                value[0] = others;
                return true;
            }, () -> { throw new AssertionError(); }));
            equal(OTHER, value[0]);
        });
        test("consent: turning the service off sticks if the guest dies during a close", () -> {
            List<String> lost = new java.util.ArrayList<>();
            for (int off = 1; off <= 2; off++) {
                // A death after the last step is a close that finished.
                for (int death = off; death <= 3; death++) {
                    A11yConsent original = A11yConsent.fresh();
                    FakeDevice device = new FakeDevice(original, OTHER);
                    device.open(original);
                    device.offBefore = off;
                    device.deathBefore = death;
                    try {
                        device.close();
                    } catch (GuestDied expected) {
                        // The next process only has what was saved and Android's list.
                    }
                    device.restart();
                    A11yConsent recovered = device.close();
                    equal(OTHER, device.services);
                    if (device.turnedOff && !refuses(recovered, original)) {
                        lost.add("off before step " + off + ", death before step " + death);
                    }
                }
            }
            equal(List.of(), lost);
        });
        test("consent: turning the service off after a death during a close sticks", () -> {
            for (int death = 1; death <= 2; death++) {
                A11yConsent original = A11yConsent.fresh();
                FakeDevice device = new FakeDevice(original, OTHER);
                device.open(original);
                device.deathBefore = death;
                try {
                    device.close();
                    throw new AssertionError("did not die");
                } catch (GuestDied expected) {
                    check(device.saved.active());
                }
                device.turnOff();
                device.restart();
                check(refuses(device.close(), original));
            }
        });
        test("consent: a death while the entry and the record differ needs a new approval", () -> {
            A11yConsent original = A11yConsent.fresh();
            FakeDevice closing = new FakeDevice(original, null);
            closing.open(original);
            closing.deathBefore = 2;
            try {
                closing.close();
                throw new AssertionError("did not die");
            } catch (GuestDied expected) {
                check(!closing.listed() && closing.saved.active());
            }
            closing.restart();
            check(refuses(closing.close(), original));

            // An open saves the active flag before it adds the entry.
            FakeDevice opening = new FakeDevice(original, null);
            opening.saved = original.begin(original.revision().toString());
            check(refuses(opening.close(), original));
        });
        test("consent: an interrupted enable cannot explain a missing entry", () -> {
            A11yConsent original = A11yConsent.fresh();
            for (boolean added : new boolean[] {false, true}) {
                FakeDevice device = new FakeDevice(original, OTHER);
                device.saved = original.begin(original.revision().toString());
                if (added) {
                    device.turnOn();
                    device.turnOff();
                }
                // The same cleanup runs whether the write failed or its reply was lost.
                check(refuses(device.close(), original));
                equal(OTHER, device.services);
            }
        });
        test("consent: a list that Android does not store saves nothing", () -> {
            for (boolean turnedOff : new boolean[] {false, true}) {
                A11yConsent original = A11yConsent.fresh();
                FakeDevice device = new FakeDevice(original, OTHER);
                device.open(original);
                device.storesList = false;
                try {
                    device.close();
                    throw new AssertionError("took a failed write for a removal");
                } catch (IllegalStateException expected) {
                    equal(List.of("remove"), device.steps);
                    check(device.listed() && device.saved.active());
                }
                device.storesList = true;
                if (turnedOff) {
                    device.turnOff();
                }
                A11yConsent recovered = device.close();
                equal(turnedOff, refuses(recovered, original));
                equal(OTHER, device.services);
            }
        });
        test("consent: an entry that is gone before the close is revoked once", () -> {
            A11yConsent original = A11yConsent.fresh();
            FakeDevice device = new FakeDevice(original, OTHER);
            device.open(original);
            device.turnOff();
            A11yConsent closed = device.close();
            check(closed.revoked() && refuses(closed, original));
            equal(closed, device.close());
            equal(OTHER, device.services);
        });
        test("consent: recovery without a session never changes the record", () -> {
            A11yConsent idle = A11yConsent.fresh();
            A11yConsent revoked = idle.begin(idle.revision().toString()).finish(false);
            for (A11yConsent consent : List.of(idle, revoked)) {
                for (boolean listed : new boolean[] {false, true}) {
                    FakeDevice device = new FakeDevice(consent, OTHER);
                    if (listed) {
                        // Someone turned the service on in Android.
                        device.turnOn();
                    }
                    equal(consent, device.close());
                    equal(consent, device.saved);
                    equal(OTHER, device.services);
                }
            }
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    /** Whether a Mac that still holds the old revision is turned away. */
    private static boolean refuses(A11yConsent consent, A11yConsent old) {
        try {
            consent.begin(old.revision().toString());
            return false;
        } catch (RequestException e) {
            equal("revoked", e.getCode());
            return true;
        }
    }

    private static final class GuestDied extends RuntimeException {
        private static final long serialVersionUID = 1L;
    }

    /**
     * Android's list and the saved consent. The user can turn the service off, and the guest can
     * die, before a step. A close takes two steps.
     */
    private static final class FakeDevice implements A11yConsent.Device {
        final List<String> steps = new java.util.ArrayList<>();
        A11yConsent saved;
        String services;
        boolean storesList = true;
        boolean turnedOff;
        boolean offDuringWrite;
        int generation;
        int offBefore;
        int deathBefore;

        FakeDevice(A11yConsent consent, String others) {
            saved = consent;
            services = others;
        }

        void open(A11yConsent allowed) throws RequestException {
            saved = saved.begin(allowed.revision().toString());
            turnOn();
        }

        A11yConsent close() {
            return saved.close(this);
        }

        void restart() {
            offBefore = 0;
            deathBefore = 0;
        }

        boolean listed() {
            return A11yServiceList.contains(services, APP, BRIDGE);
        }

        void turnOn() {
            services = A11yServiceList.add(services, APP, BRIDGE);
        }

        void turnOff() {
            if (listed()) {
                services = A11yServiceList.remove(services, APP, BRIDGE);
                generation++;
                turnedOff = true;
            }
        }

        private void step(String name) {
            steps.add(name);
            if (steps.size() == offBefore) {
                turnOff();
            }
            if (steps.size() == deathBefore) {
                throw new GuestDied();
            }
        }

        @Override
        public boolean remove() {
            step("remove");
            return A11yServiceList.disable(APP, BRIDGE, () -> generation, () -> services, others -> {
                if (!storesList) {
                    throw new IllegalStateException();
                }
                if (offDuringWrite) {
                    turnOff();
                }
                services = others;
                generation++;
                return true;
            }, () -> check(!offDuringWrite && services == null));
        }

        @Override
        public void save(A11yConsent consent) {
            step("save");
            saved = consent;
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
