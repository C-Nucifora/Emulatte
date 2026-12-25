package org.local.emulatte.guest;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.PriorityQueue;
import java.util.Random;

/**
 * Host-JVM tests for TextInputOrder. The second half runs it inside a model of the two threads
 * it sits between: the app's main thread and the input method's. They need only a JDK.
 */
final class TextInputOrderTest {
    private static int sRun;
    private static int sFailed;

    private static final int BACKSPACE = 14;
    private static final int TAB = 15;
    private static final int[] NONE = {};

    /** What the order answered when it stopped asking for confirms in {@link #confirms}. */
    private static TextInputOrder.Step sThen;

    /** Runs confirms for as long as the order asks for them. Returns how many it ran. */
    private static int confirms(TextInputOrder order, long now) {
        int count = 0;
        while ((sThen = order.next(now)) == TextInputOrder.Step.CONFIRM) {
            order.confirmed(true, now);
            count++;
        }
        return count;
    }

    public static void main(String[] args) {
        test("order: text with no keys before it goes at once", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(NONE, 0, 0);
            order.add(NONE, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            equal(TextInputOrder.Step.APPLY, order.next(0));
            // The app has yet to confirm both.
            equal(TextInputOrder.Step.CONFIRM, order.next(0));
            equal(TextInputOrder.Step.WAIT, order.next(0));
            equal(2, order.confirmed(true, 1));
            equal(TextInputOrder.Step.WAIT, order.next(1));
            equal(TextInputOrder.NEVER, order.wake(1));
        });
        test("order: an operation applied during a confirm needs the next one", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(NONE, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            equal(TextInputOrder.Step.CONFIRM, order.next(0));
            order.add(NONE, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            equal(1, order.confirmed(true, 1));
            equal(TextInputOrder.Step.CONFIRM, order.next(1));
            equal(1, order.confirmed(true, 2));
        });
        test("order: text waits for the key before it and for the app to settle", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(new int[] {BACKSPACE, -BACKSPACE}, 0, 0);
            equal(TextInputOrder.Step.WAIT, order.next(1));
            equal(TextInputOrder.KEY_WAIT_MILLIS, order.wake(1));
            order.keySeen(BACKSPACE, 0);
            // Only the press has passed. The app settles it meanwhile.
            equal(TextInputOrder.SETTLES, confirms(order, 2));
            equal(TextInputOrder.Step.WAIT, sThen);
            order.keySeen(-BACKSPACE, 0);
            for (int i = 0; i < TextInputOrder.SETTLES; i++) {
                equal(TextInputOrder.Step.CONFIRM, order.next(3));
                equal(TextInputOrder.Step.WAIT, order.next(3));
                equal(0, order.confirmed(true, 3));
            }
            equal(TextInputOrder.Step.APPLY, order.next(3));
        });
        test("order: a key that passed long ago has settled already", () -> {
            TextInputOrder order = new TextInputOrder();
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            equal(TextInputOrder.SETTLES, confirms(order, 0));
            order.add(new int[] {BACKSPACE, -BACKSPACE}, 0, 50);
            equal(TextInputOrder.Step.APPLY, order.next(50));
        });
        test("order: a confirm under way when the key passed does not count", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(NONE, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            equal(TextInputOrder.Step.CONFIRM, order.next(0));
            order.keySeen(TAB, 0);
            order.add(new int[] {TAB}, 0, 0);
            equal(1, order.confirmed(true, 1));
            equal(TextInputOrder.SETTLES, confirms(order, 1));
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: a key that never passes is given up after one last look", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(new int[] {TAB, -TAB}, 0, 0);
            order.keySeen(-TAB, 0);
            long late = TextInputOrder.KEY_WAIT_MILLIS;
            equal(TextInputOrder.SETTLES, confirms(order, 1));
            equal(TextInputOrder.Step.WAIT, order.next(late - 1));
            // A busy app hands a waiting key over before it answers the confirm.
            equal(TextInputOrder.Step.CONFIRM, order.next(late));
            equal(TextInputOrder.Step.WAIT, order.next(late + 5));
            equal(TextInputOrder.NEVER, order.wake(late + 5));
            equal(0, order.confirmed(true, late + 5));
            equal(TextInputOrder.Step.APPLY, order.next(late + 5));
        });
        test("order: an app that was busy during the last look gets the wait again", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(new int[] {TAB}, 0, 0);
            long late = TextInputOrder.KEY_WAIT_MILLIS;
            equal(TextInputOrder.Step.CONFIRM, order.next(late));
            long free = late + 300;
            equal(0, order.confirmed(true, free));
            equal(TextInputOrder.Step.WAIT, order.next(free));
            equal(free + late, order.wake(free));
            order.keySeen(TAB, free + 1);
            confirms(order, free + 1);
            equal(TextInputOrder.Step.APPLY, sThen);

            // An app that is always slow still gets its text. One key is due, so one more wait.
            order.add(new int[] {-TAB}, 0, 1_000);
            confirms(order, 1_000);
            equal(TextInputOrder.Step.CONFIRM, order.next(1_000 + late));
            order.confirmed(true, 1_300);
            equal(TextInputOrder.Step.WAIT, order.next(1_300));
            equal(TextInputOrder.Step.CONFIRM, order.next(1_300 + late));
            order.confirmed(true, 1_600);
            equal(TextInputOrder.Step.APPLY, order.next(1_600));
        });
        test("order: a key that arrives during the last look still goes first", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(new int[] {TAB}, 0, 0);
            long late = TextInputOrder.KEY_WAIT_MILLIS;
            equal(TextInputOrder.Step.CONFIRM, order.next(late));
            order.keySeen(TAB, 0);
            equal(0, order.confirmed(true, late + 300));
            equal(TextInputOrder.SETTLES, confirms(order, late + 300));
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: named keys must pass together, and what came before is forgotten", () -> {
            TextInputOrder order = new TextInputOrder();
            int[] press = {BACKSPACE, -BACKSPACE};
            // A key the Mac did not name, then the press it did.
            order.keySeen(TAB, 0);
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            confirms(order, 0);
            order.add(press, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            confirms(order, 0);
            // Nothing is left over, so the next press is awaited in full.
            order.add(press, 0, 10);
            equal(TextInputOrder.Step.WAIT, order.next(10));
            order.keySeen(BACKSPACE, 0);
            confirms(order, 10);
            equal(TextInputOrder.Step.WAIT, sThen);
            order.keySeen(-BACKSPACE, 0);
            confirms(order, 10);
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: a key that passed after the named ones stays for the next operation", () -> {
            TextInputOrder order = new TextInputOrder();
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            order.keySeen(TAB, 0);
            confirms(order, 0);
            order.add(new int[] {BACKSPACE, -BACKSPACE}, 0, 0);
            order.add(new int[] {TAB}, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            equal(TextInputOrder.Step.APPLY, order.next(0));
        });
        test("order: keys the Mac left out are counted, not named", () -> {
            TextInputOrder order = new TextInputOrder();
            int[] named = {BACKSPACE, -BACKSPACE};
            // Three presses were sent. The Mac names the last and counts the four events before.
            order.add(named, 4, 0);
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            confirms(order, 1);
            equal(TextInputOrder.Step.WAIT, sThen);
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            confirms(order, 2);
            equal(TextInputOrder.Step.WAIT, sThen);
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            confirms(order, 3);
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: a question whether input settled waits for the operation before it", () -> {
            TextInputOrder order = new TextInputOrder();
            // An editor action that moves to the next field, then the question.
            order.add(new int[] {TAB}, 0, 0);
            order.add(NONE, 0, true, 0);
            order.keySeen(TAB, 5);
            equal(TextInputOrder.SETTLES, confirms(order, 5));
            equal(TextInputOrder.Step.APPLY, sThen);
            // Those answers came before the action ran, so they do not count.
            equal(TextInputOrder.Step.CONFIRM, order.next(5));
            equal(1, order.confirmed(true, 6));
            equal(TextInputOrder.Step.CONFIRM, order.next(6));
            // The action closed the connection, so the next editor comes first.
            equal(0, order.confirmed(false, 7));
            equal(TextInputOrder.Step.CONFIRM, order.next(7));
            equal(0, order.confirmed(false, 8));
            equal(TextInputOrder.Step.WAIT, order.next(8));
            order.editorChanged();
            confirms(order, 9);
            equal(TextInputOrder.Step.APPLY, sThen);
            equal(TextInputOrder.Step.CONFIRM, order.next(9));
            equal(1, order.confirmed(true, 10));
        });
        test("order: a closed connection waits for the next editor", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(NONE, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
            equal(TextInputOrder.Step.CONFIRM, order.next(0));
            equal(1, order.confirmed(false, 5));
            order.add(NONE, 0, 6);
            equal(TextInputOrder.Step.WAIT, order.next(6));
            equal(5 + TextInputOrder.EDITOR_WAIT_MILLIS, order.wake(6));
            order.editorChanged();
            // The new editor's connection has to answer once before anything goes to it.
            equal(TextInputOrder.Step.CONFIRM, order.next(7));
            equal(TextInputOrder.Step.WAIT, order.next(7));
            equal(0, order.confirmed(true, 7));
            equal(TextInputOrder.Step.APPLY, order.next(7));

            equal(TextInputOrder.Step.CONFIRM, order.next(7));
            equal(1, order.confirmed(false, 8));
            order.add(NONE, 0, 9);
            equal(TextInputOrder.Step.WAIT, order.next(9));
            // No editor came. The operation goes on and finds none.
            equal(TextInputOrder.Step.APPLY, order.next(8 + TextInputOrder.EDITOR_WAIT_MILLIS));
        });
        test("order: a key that passes starts the wait for the next one over", () -> {
            TextInputOrder order = new TextInputOrder();
            // Android keeps the release back until a busy app has finished with the press.
            order.add(new int[] {BACKSPACE, -BACKSPACE, BACKSPACE, -BACKSPACE}, 0, 0);
            long late = TextInputOrder.KEY_WAIT_MILLIS;
            equal(TextInputOrder.Step.CONFIRM, order.next(late));
            order.keySeen(BACKSPACE, late + 50);
            equal(0, order.confirmed(true, late + 50));
            equal(TextInputOrder.SETTLES, confirms(order, late + 51));
            equal(TextInputOrder.Step.WAIT, sThen);
            equal(2 * late + 50, order.wake(late + 51));
            order.keySeen(-BACKSPACE, late + 60);
            order.keySeen(BACKSPACE, late + 61);
            order.keySeen(-BACKSPACE, late + 62);
            equal(TextInputOrder.SETTLES, confirms(order, late + 63));
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: keys that keep passing cannot hold an operation for ever", () -> {
            TextInputOrder order = new TextInputOrder();
            order.add(new int[] {TAB}, 0, 0);
            long now = 0;
            int waits = 0;
            while (true) {
                order.keySeen(BACKSPACE, now);
                now += TextInputOrder.KEY_WAIT_MILLIS;
                confirms(order, now);
                if (sThen == TextInputOrder.Step.APPLY) {
                    break;
                }
                waits++;
                check(waits < 10, "the operation never went");
            }
        });
        test("order: keys of an operation that gave up do not stand in for later ones", () -> {
            TextInputOrder order = new TextInputOrder();
            int[] press = {BACKSPACE, -BACKSPACE};
            // The app takes Tab before the input method sees it. Backspace passes.
            order.add(new int[] {TAB, -TAB, BACKSPACE, -BACKSPACE}, 0, 0);
            order.keySeen(BACKSPACE, 0);
            order.keySeen(-BACKSPACE, 0);
            confirms(order, TextInputOrder.KEY_WAIT_MILLIS);
            equal(TextInputOrder.Step.APPLY, sThen);
            confirms(order, 200);
            // The next Backspace has not passed yet, so the text behind it waits.
            order.add(press, 0, 200);
            equal(TextInputOrder.Step.WAIT, order.next(200));
            order.keySeen(BACKSPACE, 201);
            order.keySeen(-BACKSPACE, 201);
            confirms(order, 202);
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: a key that passes after its operation gave up is not taken for the next", () -> {
            TextInputOrder order = new TextInputOrder();
            int[] press = {BACKSPACE, -BACKSPACE};
            order.add(press, 0, 0);
            confirms(order, 0);
            confirms(order, TextInputOrder.KEY_WAIT_MILLIS);
            equal(TextInputOrder.Step.APPLY, sThen);
            // The press passes at last. The next one is still on its way.
            order.keySeen(BACKSPACE, 300);
            order.keySeen(-BACKSPACE, 300);
            confirms(order, 300);
            order.add(press, 0, 310);
            confirms(order, 310);
            equal(TextInputOrder.Step.WAIT, sThen);
            order.keySeen(BACKSPACE, 320);
            order.keySeen(-BACKSPACE, 320);
            confirms(order, 320);
            equal(TextInputOrder.Step.APPLY, sThen);
            // And nothing is left over for the one after that.
            order.add(press, 0, 330);
            confirms(order, 330);
            equal(TextInputOrder.Step.WAIT, sThen);
        });
        test("order: a key that never comes holds up only two more operations", () -> {
            TextInputOrder order = new TextInputOrder();
            int[] press = {BACKSPACE, -BACKSPACE};
            order.add(press, 0, 0);
            confirms(order, TextInputOrder.KEY_WAIT_MILLIS);
            equal(TextInputOrder.Step.APPLY, sThen);
            int held = 0;
            for (long now = 1_000; now < 6_000; now += 1_000) {
                order.keySeen(BACKSPACE, now);
                order.keySeen(-BACKSPACE, now);
                order.add(press, 0, now);
                confirms(order, now);
                if (sThen == TextInputOrder.Step.WAIT) {
                    held++;
                    confirms(order, now + TextInputOrder.KEY_WAIT_MILLIS);
                }
                equal(TextInputOrder.Step.APPLY, sThen);
                confirms(order, now + 500);
            }
            equal(TextInputOrder.MAX_DOUBTS, held);

            // Another key that passes shows at once that the first is not coming.
            order.add(new int[] {TAB}, 0, 7_000);
            confirms(order, 7_000);
            confirms(order, 7_000 + TextInputOrder.KEY_WAIT_MILLIS);
            equal(TextInputOrder.Step.APPLY, sThen);
            order.keySeen(BACKSPACE, 7_200);
            order.keySeen(-BACKSPACE, 7_200);
            order.add(press, 0, 7_200);
            confirms(order, 7_200);
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: a full list does not hide that the last press is missing", () -> {
            TextInputOrder order = new TextInputOrder();
            int presses = 40;
            int[] named = new int[TextInputOrder.MAX_KEYS];
            for (int i = 0; i < named.length; i++) {
                named[i] = i % 2 == 0 ? BACKSPACE : -BACKSPACE;
            }
            for (int i = 0; i < presses - 1; i++) {
                order.keySeen(BACKSPACE, 0);
                order.keySeen(-BACKSPACE, 0);
            }
            confirms(order, 0);
            order.add(named, 2 * presses - named.length, 0);
            equal(TextInputOrder.Step.WAIT, order.next(0));
            order.keySeen(BACKSPACE, 1);
            order.keySeen(-BACKSPACE, 1);
            confirms(order, 1);
            equal(TextInputOrder.Step.APPLY, sThen);
        });
        test("order: only so many passed keys are remembered", () -> {
            TextInputOrder order = new TextInputOrder();
            order.keySeen(TAB, 0);
            for (int i = 0; i < TextInputOrder.MAX_SEEN; i++) {
                order.keySeen(BACKSPACE, 0);
            }
            order.add(new int[] {TAB}, 0, 0);
            confirms(order, 0);
            equal(TextInputOrder.Step.WAIT, sThen);
            // The newest are kept, also when the Mac counts more than fit.
            order.reset();
            for (int i = 0; i < TextInputOrder.MAX_SEEN + 10; i++) {
                order.keySeen(BACKSPACE, 0);
            }
            confirms(order, 0);
            order.add(new int[] {BACKSPACE, BACKSPACE}, TextInputOrder.MAX_SEEN + 8, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
        });
        test("order: reset forgets operations, keys and confirms", () -> {
            TextInputOrder order = new TextInputOrder();
            order.keySeen(TAB, 0);
            order.add(new int[] {-TAB}, 0, 0);
            equal(TextInputOrder.Step.CONFIRM, order.next(0));
            order.reset();
            equal(TextInputOrder.Step.WAIT, order.next(0));
            order.add(NONE, 0, 0);
            equal(TextInputOrder.Step.APPLY, order.next(0));
        });

        test("model: without ordering the app sees text and keys out of order", () -> {
            int wrong = 0;
            for (int seed = 0; seed < 300; seed++) {
                Model model = new Model(seed, false, false);
                model.run();
                if (!model.inOrder()) {
                    wrong++;
                }
            }
            check(wrong > 0, "the model must be able to show the fault");
        });
        test("model: the app sees text and keys in the Mac's order", () -> {
            for (int seed = 0; seed < 4_000; seed++) {
                Model model = new Model(seed, true, false);
                model.run();
                check(model.finished(), "seed " + seed + " did not finish");
                check(model.inOrder(), "seed " + seed + ": " + model.seen());
                check(model.lost.isEmpty(), "seed " + seed + " lost " + model.lost);
            }
        });
        test("model: text after a key that moves input lands in the new editor", () -> {
            for (int seed = 0; seed < 4_000; seed++) {
                Model model = new Model(seed, true, true);
                model.run();
                check(model.finished(), "seed " + seed + " did not finish");
                check(model.inOrder(), "seed " + seed + ": " + model.seen());
                check(model.lost.isEmpty(), "seed " + seed + " lost " + model.lost);
                check(model.misplaced.isEmpty(), "seed " + seed + " misplaced " + model.misplaced);
            }
        });

        test("model: a keyboard that stalls upsets only the text behind the late keys", () -> {
            int late = 0;
            int upset = 0;
            for (int seed = 0; seed < 4_000; seed++) {
                Model model = new Model(seed, true, false);
                model.stalls = true;
                model.run();
                check(model.finished(), "seed " + seed + " did not finish");
                late += model.overtaken(true);
                if (model.overtaken(false) > 0) {
                    upset++;
                }
            }
            // Android gives a key no number, so after several stalls in a row two presses of
            // the same key can still be mixed up.
            check(upset <= 4, upset + " runs upset text behind keys that were on time");
            check(late > 0, "the model must be able to make a key late");
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed != 0) {
            System.exit(1);
        }
    }

    /**
     * The Mac, the app's main thread and the input method's main thread, with every hop between
     * them taking a random time. Times are microseconds.
     *
     * A thread works as Android's Looper does. It first takes everything that waits on its file
     * descriptors, which is where keys and the input method's answers to them arrive. Then it
     * takes one message, which is where InputConnection calls arrive. Another thread can run
     * between the two steps, and a message can keep the thread busy for a long time.
     *
     * Keys go through Android's input dispatcher. It gives the app one key at a time. The next
     * leaves once the app has finished with the one before, or after half a second. See
     * InputDispatcher::shouldWaitToSendKeyLocked.
     */
    private static final class Model {
        private record Event(long time, long serial, Runnable action) {}

        /** One thing in the script: a raw key event, or text when {@code key} is 0. */
        private record Item(int id, int key) {}

        private final class Thread {
            final ArrayDeque<Runnable> descriptors = new ArrayDeque<>();
            final ArrayDeque<Runnable> messages = new ArrayDeque<>();
            final long busiest;
            boolean idle = true;

            Thread(long busiest) {
                this.busiest = busiest;
            }

            void descriptor(Runnable action) {
                descriptors.addLast(action);
                wake();
            }

            void message(Runnable action) {
                messages.addLast(action);
                wake();
            }

            private void wake() {
                if (idle) {
                    idle = false;
                    at(now, this::poll);
                }
            }

            private void poll() {
                while (!descriptors.isEmpty()) {
                    descriptors.removeFirst().run();
                }
                // Now and then the thread loses the processor right here.
                long gap = random.nextInt(50) == 0 ? random.nextInt(3_000) : random.nextInt(5);
                at(now + gap, this::pick);
            }

            private void pick() {
                Runnable message = messages.pollFirst();
                if (message == null) {
                    if (descriptors.isEmpty()) {
                        idle = true;
                    } else {
                        at(now, this::poll);
                    }
                    return;
                }
                message.run();
                long took = random.nextInt(20) == 0 ? random.nextLong(busiest) : random.nextInt(200);
                at(now + 1 + took, this::poll);
            }
        }

        /** A way from one place to another that keeps what it carries in order. */
        private final class Path {
            final int fastest;
            final int slowest;
            long last;

            Path(int fastest, int slowest) {
                this.fastest = fastest;
                this.slowest = slowest;
            }

            void carry(Runnable arrival) {
                last = Math.max(last + 1, now + fastest + random.nextInt(slowest - fastest));
                at(last, arrival);
            }
        }

        /** The way from the Mac to Android's input dispatcher now and then stops for a while. */
        boolean stalls;
        /** When each key left the Mac, and those that reached the input method too late. */
        final HashMap<Integer, Long> sentAt = new HashMap<>();
        final HashSet<Integer> lateKeys = new HashSet<>();

        final Random random;
        final boolean ordered;
        final PriorityQueue<Event> events = new PriorityQueue<>((a, b) ->
                a.time() != b.time() ? Long.compare(a.time(), b.time())
                        : Long.compare(a.serial(), b.serial()));
        long now;
        long serial;

        final Thread app = new Thread(400_000);
        final Thread method = new Thread(3_000);
        final Path stream = new Path(200, 3_000);
        final Path keyboard = new Path(500, 8_000);
        final Path calls = new Path(50, 300);
        final Path replies = new Path(70, 400);
        final Path system = new Path(100, 2_000);
        final Path applied = new Path(200, 3_000);
        final Path input = new Path(50, 500);
        final Path finished = new Path(50, 500);

        // The input dispatcher.
        final ArrayDeque<Item> undelivered = new ArrayDeque<>();
        int unfinished;
        long dispatchAt = TextInputOrder.NEVER;

        // The Mac. It sends a key only once Android has dealt with the text before it, and
        // sends text behind a waiting key only after that key.
        final ArrayList<Item> script = new ArrayList<>();
        final ArrayDeque<Item> held = new ArrayDeque<>();
        final ArrayList<Integer> keysSinceText = new ArrayList<>();
        int textSent;
        int textApplied;

        // The app.
        final ArrayList<Integer> seen = new ArrayList<>();
        final ArrayList<Integer> lost = new ArrayList<>();
        final ArrayList<Integer> misplaced = new ArrayList<>();
        final ArrayList<Integer> expectedEditor = new ArrayList<>();
        int connection;

        // The input method.
        final TextInputOrder order = new TextInputOrder();
        final ArrayDeque<Item> waiting = new ArrayDeque<>();
        int methodConnection;
        int acknowledged;
        long timer = TextInputOrder.NEVER;

        Model(long seed, boolean ordered, boolean moves) {
            random = new Random(seed);
            this.ordered = ordered;
            int editor = 0;
            int count = 8 + random.nextInt(24);
            for (int id = 0; id < count; id++) {
                if (random.nextInt(3) == 0) {
                    int code = moves && random.nextInt(3) == 0 ? TAB : BACKSPACE;
                    script.add(new Item(id, code));
                    expectedEditor.add(-1);
                    id++;
                    script.add(new Item(id, -code));
                    expectedEditor.add(-1);
                    if (code == TAB) {
                        editor++;
                    }
                } else {
                    script.add(new Item(id, 0));
                    expectedEditor.add(editor);
                }
            }
            long time = 0;
            for (Item item : script) {
                // Typing is sometimes instant, as when one press both types and sends a key.
                time += random.nextInt(4) == 0 ? random.nextInt(50) : random.nextInt(60_000);
                at(time, () -> {
                    held.addLast(item);
                    drain();
                });
            }
            // Other work in the app, so that calls and keys find it busy.
            for (long busy = random.nextInt(20_000); busy < time + 200_000;
                    busy += random.nextInt(40_000)) {
                at(busy, () -> app.message(() -> { }));
            }
        }

        void run() {
            while (!events.isEmpty()) {
                Event event = events.poll();
                now = event.time();
                event.action().run();
            }
        }

        boolean finished() {
            return seen.size() + lost.size() == script.size() && acknowledged == textSent;
        }

        boolean inOrder() {
            for (int i = 1; i < seen.size(); i++) {
                if (seen.get(i) < seen.get(i - 1)) {
                    return false;
                }
            }
            return true;
        }

        /** How many times text overtook a key that was late, or one that was not. */
        int overtaken(boolean wasLate) {
            int count = 0;
            for (int i = 0; i < seen.size(); i++) {
                for (int j = 0; j < i; j++) {
                    if (seen.get(j) > seen.get(i) && lateKeys.contains(seen.get(i)) == wasLate) {
                        count++;
                    }
                }
            }
            return count;
        }

        String seen() {
            return seen.toString();
        }

        private void at(long time, Runnable action) {
            events.add(new Event(time, serial++, action));
        }

        // The Mac

        private void drain() {
            while (!held.isEmpty()) {
                Item item = held.peekFirst();
                if (item.key() != 0) {
                    if (ordered && textSent > textApplied) {
                        return;
                    }
                    held.removeFirst();
                    keysSinceText.add(item.key());
                    sentAt.put(item.id(), now);
                    if (stalls && random.nextInt(8) == 0) {
                        keyboard.last = Math.max(keyboard.last, now) + random.nextInt(600_000);
                    }
                    keyboard.carry(() -> {
                        undelivered.addLast(item);
                        dispatch();
                    });
                } else {
                    held.removeFirst();
                    int[] keys = keysSinceText.stream().mapToInt(Integer::intValue).toArray();
                    keysSinceText.clear();
                    textSent++;
                    stream.carry(() -> method.message(() -> operation(item, keys)));
                }
            }
        }

        // The input dispatcher

        private void dispatch() {
            while (!undelivered.isEmpty()) {
                if (unfinished > 0) {
                    if (dispatchAt == TextInputOrder.NEVER) {
                        dispatchAt = now + 500_000;
                        at(dispatchAt, this::dispatch);
                    }
                    if (now < dispatchAt) {
                        return;
                    }
                }
                dispatchAt = TextInputOrder.NEVER;
                unfinished++;
                Item item = undelivered.removeFirst();
                input.carry(() -> app.descriptor(() -> keyArrived(item)));
            }
        }

        // The app's main thread

        /** A key from the system. The input method gets to look at it first. */
        private void keyArrived(Item item) {
            // A socket: the other end can read it as soon as it is written.
            method.descriptor(() -> keyPassing(item));
        }

        /** The input method did not want the key, so the views get it. */
        private void keyAnswered(Item item) {
            seen.add(item.id());
            if (item.key() == TAB) {
                // The focus moves. The app closes the connection in a later message.
                app.message(() -> {
                    connection++;
                    int opened = connection;
                    system.carry(() -> method.message(() -> editorStarted(opened)));
                });
            }
            finished.carry(() -> {
                unfinished--;
                dispatch();
            });
        }

        private void commit(Item item, int target) {
            if (target != connection) {
                lost.add(item.id());
                return;
            }
            seen.add(item.id());
            if (expectedEditor.get(item.id()) != connection) {
                misplaced.add(item.id());
            }
        }

        // The input method's main thread

        private void keyPassing(Item item) {
            if (now - sentAt.get(item.id()) > TextInputOrder.KEY_WAIT_MILLIS * 1_000) {
                lateKeys.add(item.id());
            }
            if (ordered) {
                order.keySeen(item.key(), now / 1_000);
            }
            app.descriptor(() -> keyAnswered(item));
            method.message(this::pump);
        }

        private void operation(Item item, int[] keys) {
            if (!ordered) {
                int target = methodConnection;
                calls.carry(() -> app.message(() -> commit(item, target)));
                acknowledge(1);
                return;
            }
            waiting.addLast(item);
            order.add(keys, 0, now / 1_000);
            pump();
        }

        private void editorStarted(int opened) {
            methodConnection = opened;
            order.editorChanged();
            pump();
        }

        private void pump() {
            while (true) {
                switch (order.next(now / 1_000)) {
                    case APPLY -> {
                        Item item = waiting.removeFirst();
                        int target = methodConnection;
                        calls.carry(() -> app.message(() -> commit(item, target)));
                    }
                    case CONFIRM -> {
                        // Another thread makes the call, a little later.
                        at(now + 5 + random.nextInt(200), () -> {
                            int target = methodConnection;
                            calls.carry(() -> app.message(() -> {
                                boolean open = target == connection;
                                replies.carry(() -> method.message(
                                        () -> confirmed(open || target != methodConnection)));
                            }));
                        });
                    }
                    case WAIT -> {
                        long wake = order.wake(now / 1_000);
                        if (wake != TextInputOrder.NEVER && wake != timer) {
                            timer = wake;
                            at(wake * 1_000 + 999, () -> method.message(this::pump));
                        }
                        return;
                    }
                }
            }
        }

        private void confirmed(boolean open) {
            acknowledge(order.confirmed(open, now / 1_000));
            // In a later message, so that a key which was already waiting is seen first.
            method.message(this::pump);
        }

        private void acknowledge(int count) {
            for (int i = 0; i < count; i++) {
                acknowledged++;
                applied.carry(() -> {
                    textApplied++;
                    drain();
                });
            }
        }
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

    private static void check(boolean condition, String what) {
        if (!condition) {
            throw new AssertionError(what);
        }
    }

    private static void equal(Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected " + expected + " but got " + actual);
        }
    }
}
