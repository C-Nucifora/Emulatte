package org.local.emulatte.guest;

import java.util.Arrays;

/**
 * Host-JVM tests for the parts of text input that use no Android classes: TextInputTracker and
 * TextInputRules. They need only a JDK.
 */
final class TextInputTest {
    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("tracker: confirmed typing can be replaced, again and again", () -> {
            TextInputTracker tracker = at(5);
            tracker.committed(1, 0);
            check(!tracker.reported(6, 6, 1), "the caret moved as typed");
            // Press and hold: delete the letter, type the accented one. The caret ends up where
            // the editor last reported it, so the editor has nothing new to say.
            for (long now : new long[] {600, 5_000, 60_000}) {
                check(tracker.canDelete(1, now), "replace at " + now);
                tracker.deleted(1, now);
                tracker.committed(1, now);
            }
        });
        test("tracker: more than the Mac typed is never deleted", () -> {
            TextInputTracker tracker = at(5);
            tracker.committed(2, 0);
            check(!tracker.canDelete(3, 1), "three units when two were typed");
            check(!tracker.canDelete(1, 2), "a refusal forgets the typing");
        });
        test("tracker: a caret that something else moved forgets the typing", () -> {
            TextInputTracker tracker = at(5);
            tracker.committed(3, 0);
            check(!tracker.reported(8, 8, 1), "the caret moved as typed");
            check(tracker.reported(2, 2, 2), "a tap elsewhere is a surprise");
            check(!tracker.canDelete(1, 3), "nothing typed sits before the new caret");
            check(!tracker.reported(4, 4, 4), "nothing more to lose");
        });
        test("tracker: late and skipped reports are not surprises", () -> {
            TextInputTracker late = at(5);
            late.committed(1, 0);
            late.committed(1, 1);
            check(!late.reported(6, 6, 2), "the first letter, reported after the second");
            check(!late.reported(7, 7, 3), "the second letter");
            check(late.canDelete(2, 4), "both letters");

            TextInputTracker batched = at(5);
            batched.committed(1, 0);
            batched.committed(1, 1);
            check(!batched.reported(7, 7, 2), "only the last state");
            check(batched.canDelete(2, 3), "both letters");
        });
        test("tracker: an editor that reports every step of a replacement", () -> {
            TextInputTracker tracker = at(5);
            tracker.committed(1, 0);
            check(!tracker.reported(6, 6, 1), "typed");
            tracker.deleted(1, 400);
            tracker.committed(1, 400);
            check(!tracker.reported(5, 5, 401), "deleted");
            check(!tracker.reported(6, 6, 402), "typed again");
            check(tracker.canDelete(1, 5_000), "still the Mac's letter");
        });
        test("tracker: an editor that stops confirming has turned the typing down", () -> {
            TextInputTracker tracker = at(5);
            tracker.committed(1, 0);
            check(!tracker.reported(6, 6, 1), "this editor reports");
            tracker.committed(1, 100);
            check(tracker.canDelete(1, 100 + TextInputTracker.CONFIRM_MILLIS), "not overdue yet");
            check(!tracker.canDelete(1, 101 + TextInputTracker.CONFIRM_MILLIS), "overdue");
            check(!tracker.canDelete(1, 102 + TextInputTracker.CONFIRM_MILLIS), "and forgotten");
        });
        test("tracker: an editor that never reports is taken at its word", () -> {
            // It did not say where its caret was either, so nothing shows that it reports.
            TextInputTracker tracker = new TextInputTracker();
            tracker.start(-1, -1);
            tracker.committed(1, 0);
            tracker.seen(1);
            check(tracker.canDelete(1, 60_000), "no report was ever due");
        });
        test("tracker: an editor that knows its caret has to confirm the first typing too", () -> {
            // A field that takes digits only, or a full one. It turns the letter down and so
            // has nothing to report. What stands before the caret is not the Mac's.
            TextInputTracker tracker = at(3);
            tracker.committed(1, 0);
            check(!tracker.canDelete(1, 1 + TextInputTracker.CONFIRM_MILLIS), "never confirmed");
            check(!tracker.canDelete(1, 2 + TextInputTracker.CONFIRM_MILLIS), "and forgotten");
        });
        test("tracker: silence after the app ran the typing counts sooner", () -> {
            TextInputTracker tracker = at(3);
            tracker.committed(1, 0);
            check(tracker.canDelete(1, 5), "the report may still be on its way");
            tracker.seen(10);
            tracker.seen(40);
            check(tracker.canDelete(1, 10 + TextInputTracker.SEEN_MILLIS), "still within reach");
            check(!tracker.canDelete(1, 11 + TextInputTracker.SEEN_MILLIS), "turned down");

            // A report in time settles it, whatever the app said first.
            TextInputTracker confirmed = at(3);
            confirmed.committed(1, 0);
            confirmed.seen(10);
            check(!confirmed.reported(4, 4, 20), "the caret moved as typed");
            check(confirmed.canDelete(1, 60_000), "confirmed typing stays");

            // New typing starts a new wait.
            TextInputTracker again = at(3);
            again.committed(1, 0);
            again.seen(10);
            again.committed(1, 300);
            check(again.canDelete(1, 350), "the second letter has not been run yet");
            again.seen(360);
            check(!again.canDelete(1, 361 + TextInputTracker.SEEN_MILLIS), "neither was confirmed");
        });
        test("tracker: typing over a selection counts only the new text", () -> {
            TextInputTracker tracker = new TextInputTracker();
            tracker.start(2, 6);
            check(!tracker.canDelete(1, 0), "a selection is not the Mac's typing");
            tracker.committed(1, 1);
            check(!tracker.reported(3, 3, 2), "the selection became one letter");
            check(tracker.canDelete(1, 3), "that letter");

            TextInputTracker reversed = at(5);
            check(!reversed.reported(9, 3, 0), "nothing typed yet, so nothing lost");
            reversed.committed(2, 1);
            check(!reversed.reported(5, 5, 2), "typed over the selection from 3 to 9");
        });
        test("tracker: composing text is replaced in place", () -> {
            TextInputTracker tracker = at(5);
            tracker.composed(2, 0);
            equal(5, tracker.composingStart());
            check(!tracker.reported(7, 7, 1), "ni");
            tracker.composed(3, 2);
            check(!tracker.reported(8, 8, 3), "nih");
            tracker.committed(1, 4);
            equal(-1, tracker.composingStart());
            check(!tracker.reported(6, 6, 5), "one character replaced all three");
            check(tracker.canDelete(1, 6), "the committed character");
            check(!tracker.canDelete(2, 7), "but not what stood before the composition");
        });
        test("tracker: finished composing text is the Mac's typing", () -> {
            TextInputTracker tracker = at(5);
            tracker.composed(2, 0);
            check(!tracker.canDelete(1, 1), "not while it is composing");
            TextInputTracker finished = at(5);
            finished.composed(2, 0);
            finished.finished();
            check(finished.canDelete(2, 1), "both units");
        });
        test("tracker: composing text is open until something ends it", () -> {
            TextInputTracker tracker = at(5);
            check(!tracker.composing(), "nothing composed yet");
            tracker.composed(2, 0);
            check(tracker.composing(), "composed");
            tracker.finished();
            check(!tracker.composing(), "finished");
            tracker.composed(2, 1);
            tracker.committed(3, 2);
            check(!tracker.composing(), "a commit replaces it");
            tracker.composed(2, 3);
            tracker.disturbed();
            check(!tracker.composing(), "a key may have ended it");
            tracker.composed(2, 4);
            tracker.start(0, 0);
            check(!tracker.composing(), "a new editor has none");
            // An editor that started over keeps the text as ordinary text.
            tracker.composed(2, 5);
            tracker.restart(2, 2);
            check(!tracker.composing(), "the same editor started over");
        });
        test("tracker: a caret inside the composing text", () -> {
            TextInputTracker tracker = at(0);
            tracker.composed(4, 0);
            tracker.selected(2, 2, 0);
            check(!tracker.reported(4, 4, 1), "the text arrived");
            check(!tracker.reported(2, 2, 2), "then the caret moved inside it");
            tracker.finished();
            check(!tracker.canDelete(3, 3), "only two units sit before the caret");
            TextInputTracker again = at(0);
            again.composed(4, 0);
            again.selected(2, 2, 0);
            again.finished();
            check(again.canDelete(2, 1), "those two");
        });
        test("tracker: composing text that the app moved is not counted", () -> {
            TextInputTracker tracker = at(5);
            tracker.composed(2, 0);
            check(!tracker.reported(7, 7, 1), "ni");
            check(tracker.reported(0, 0, 2), "the app moved the caret");
            equal(-1, tracker.composingStart());
            tracker.committed(1, 3);
            check(tracker.canDelete(1, 4), "the commit leaves the caret after its own text");
            check(!tracker.canDelete(2, 5), "and after nothing else of the Mac's");
        });
        test("tracker: a restart keeps the typing only if the caret stayed", () -> {
            TextInputTracker same = at(5);
            same.committed(2, 0);
            check(!same.restart(7, 7), "the caret is where the typing left it");
            check(same.canDelete(2, 1), "both units");

            TextInputTracker composing = at(5);
            composing.composed(2, 0);
            check(!composing.restart(7, 7), "the app kept the composing text as text");
            equal(-1, composing.composingStart());
            check(composing.canDelete(2, 1), "both units");

            TextInputTracker moved = at(5);
            moved.committed(2, 0);
            check(moved.restart(0, 0), "the app rewrote its text");
            check(!moved.canDelete(1, 1), "nothing typed is known to remain");

            TextInputTracker unknown = at(5);
            unknown.committed(2, 0);
            check(unknown.restart(-1, -1), "the editor no longer says where the caret is");
            check(!at(5).restart(0, 0), "nothing was typed, so nothing is lost");
        });
        test("tracker: a key or an action makes the caret unknown", () -> {
            TextInputTracker tracker = at(5);
            tracker.committed(2, 0);
            tracker.disturbed();
            check(!tracker.canDelete(1, 1), "the key may have deleted it");
            check(!tracker.reported(9, 9, 2), "the first report afterwards is no surprise");
            tracker.committed(1, 3);
            check(!tracker.reported(10, 10, 4), "typing counts again");
            check(tracker.canDelete(1, 5), "one unit");
        });
        test("tracker: an editor that never says where the caret is", () -> {
            TextInputTracker tracker = new TextInputTracker();
            tracker.start(-1, -1);
            tracker.committed(2, 0);
            check(tracker.canDelete(2, 60_000), "typing is trusted");
            check(!tracker.reported(4, 4, 60_001), "the first report is no surprise");
            check(tracker.reported(-1, -1, 60_002), "losing the selection is");
        });

        test("rules: ports are the engine's 16 scanouts", () -> {
            equal(0, TextInputRules.port(0));
            equal(15, TextInputRules.port(15));
            for (long port : new long[] {-1, 16, (1L << 32) + 3, Long.MIN_VALUE}) {
                rejected(" " + port + " ", () -> TextInputRules.port(port));
            }
        });
        test("rules: password fields, hidden or shown", () -> {
            // InputType: text, number, then the four password variations.
            for (int type : new int[] {0x81, 0x91, 0xe1, 0x12, 0x81 | 0x80000, 0x12 | 0x2000}) {
                check(TextInputRules.isPassword(type), Integer.toHexString(type));
            }
            // Text, number, email, multi-line text, a number with the text password variation
            // and the editor that wants raw keys.
            for (int type : new int[] {0x1, 0x2, 0x21, 0x20001, 0x82, 0x11, 0}) {
                check(!TextInputRules.isPassword(type), Integer.toHexString(type));
            }
        });
        test("rules: Android's own lock credential stays on the raw keyboard", () -> {
            check(TextInputRules.isLockCredential("com.android.systemui", 0x81), "lock screen");
            check(TextInputRules.isLockCredential("com.android.settings", 0x12), "choosing a PIN");
            check(!TextInputRules.isLockCredential("com.android.settings", 0x1), "a search box");
            check(!TextInputRules.isLockCredential("com.example.bank", 0x81), "an app's password");
            check(!TextInputRules.isLockCredential(null, 0x81), "no package");
            check(TextInputRules.takesRawPassword(2, 2, false), "the field's own port");
            check(!TextInputRules.takesRawPassword(1, 2, false), "another port");
            check(!TextInputRules.takesRawPassword(0, -1, false), "no field, no lock screen");
            check(TextInputRules.takesRawPassword(0, -1, true), "the lock screen's PIN pad");
            check(!TextInputRules.takesRawPassword(3, -1, true), "an app's port while locked");
        });
        test("rules: keys need a real code and only modifier bits", () -> {
            check(TextInputRules.isKey(66, 0, 320), "Enter");
            check(TextInputRules.isKey(21, 0x1 | 0x1000, 320), "Shift-Control-Left");
            check(TextInputRules.isKey(320, 0x70000 | 0x32 | 0xc1 | 0x7000, 320), "all modifiers");
            check(!TextInputRules.isKey(0, 0, 320), "KEYCODE_UNKNOWN");
            check(!TextInputRules.isKey(321, 0, 320), "past the last code");
            check(!TextInputRules.isKey(-1, 0, 320), "negative");
            check(!TextInputRules.isKey(66, 0x100000, 320), "Caps Lock is not a modifier here");
            check(!TextInputRules.isKey(66, 1L << 40, 320), "bits beyond an int");
        });
        test("rules: a caret on a rotated display maps to the panel", () -> {
            // A 200 by 100 display, which is a 100 by 200 panel when it is turned a quarter.
            same(new int[] {10, 20, 30, 60, 200, 100},
                    TextInputRules.panelRect(10, 20, 30, 60, 200, 100, 0));
            same(new int[] {40, 10, 80, 30, 100, 200},
                    TextInputRules.panelRect(10, 20, 30, 60, 200, 100, 1));
            same(new int[] {170, 40, 190, 80, 200, 100},
                    TextInputRules.panelRect(10, 20, 30, 60, 200, 100, 2));
            same(new int[] {20, 170, 60, 190, 100, 200},
                    TextInputRules.panelRect(10, 20, 30, 60, 200, 100, 3));
            // The display's top left corner lands on a different panel corner each time.
            same(new int[] {100, 0, 100, 0, 100, 200},
                    TextInputRules.panelRect(0, 0, 0, 0, 200, 100, 1));
            same(new int[] {0, 200, 0, 200, 100, 200},
                    TextInputRules.panelRect(0, 0, 0, 0, 200, 100, 3));
            // A caret has no width. Fractions round outwards.
            same(new int[] {10, 20, 11, 61, 200, 100},
                    TextInputRules.panelRect(10.4f, 20.6f, 10.4f, 60.2f, 200, 100, 0));
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    /** A tracker for an editor whose caret starts at this offset. */
    private static TextInputTracker at(int caret) {
        TextInputTracker tracker = new TextInputTracker();
        tracker.start(caret, caret);
        return tracker;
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

    private static void equal(long expected, long actual) {
        if (expected != actual) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }

    private static void same(int[] expected, int[] actual) {
        if (!Arrays.equals(expected, actual)) {
            throw new AssertionError("expected " + Arrays.toString(expected)
                    + ", got " + Arrays.toString(actual));
        }
    }

    private static void rejected(String part, Body body) {
        try {
            body.run();
        } catch (RequestException e) {
            if (!e.getMessage().contains(part)) {
                throw new AssertionError("expected \"" + part + "\" in: " + e.getMessage());
            }
            return;
        } catch (Exception e) {
            throw new AssertionError("expected a RequestException, got " + e);
        }
        throw new AssertionError("expected a RequestException");
    }
}
