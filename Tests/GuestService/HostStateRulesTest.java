package org.local.emulatte.guest;

import java.util.Arrays;
import java.util.EnumSet;
import java.util.List;
import java.util.Map;

/** Host-JVM tests for HostStateRules. Run them with run.sh, which needs only a JDK. */
final class HostStateRulesTest {
    private static final String LIGHT = "light";
    private static final String DARK = "dark";

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("parse: every field is optional", () -> {
            HostStateRules.Request request = HostStateRules.parse(
                    null, null, null, null, null, null, null);
            equal(Map.of(), request.wanted());
            equal(EnumSet.noneOf(HostStateRules.Item.class), request.resume());
        });
        test("parse: values become the strings that are compared", () -> {
            HostStateRules.Request request = HostStateRules.parse(
                    DARK, false, 1, List.of("en-au", "fr-FR"), null, null,
                    List.of("hour24", "languages"));
            equal(Map.of(
                    HostStateRules.Item.APPEARANCE, DARK,
                    HostStateRules.Item.HOUR24, "12",
                    HostStateRules.Item.FONT_SCALE, "1.0",
                    HostStateRules.Item.LANGUAGES, "en-AU,fr-FR"), request.wanted());
            equal(EnumSet.of(HostStateRules.Item.HOUR24, HostStateRules.Item.LANGUAGES),
                    request.resume());
            equal("24", HostStateRules.parse(null, true, null, null, null, null, null)
                    .wanted().get(HostStateRules.Item.HOUR24));
        });
        test("parse: wrong types and unknown values are rejected", () -> {
            rejected("appearance", () ->
                    HostStateRules.parse("auto", null, null, null, null, null, null));
            rejected("appearance", () ->
                    HostStateRules.parse(1, null, null, null, null, null, null));
            rejected("hour24", () ->
                    HostStateRules.parse(null, "true", null, null, null, null, null));
            rejected("fontScale", () ->
                    HostStateRules.parse(null, null, "1.0", null, null, null, null));
            rejected("resume", () ->
                    HostStateRules.parse(null, null, null, null, null, null, "hour24"));
            rejected("unknown item",
                    () ->
                            HostStateRules.parse(
                                    null, null, null, null, null, null, List.of("clock")));
        });
        test("parse: the font scale stays in the range of Android's setting", () -> {
            for (double scale : new double[] {0.85, 1.15, 1.3, 2.0}) {
                HostStateRules.parse(null, null, scale, null, null, null, null);
            }
            for (double scale : new double[] {
                    Math.nextDown(0.85), Math.nextUp(2.0), 0.84, 2.01, 0, -1, Double.NaN, 1e40}) {
                rejected("fontScale", () ->
                        HostStateRules.parse(null, null, scale, null, null, null, null));
            }
        });
        test("parse: motion and contrast are optional booleans", () -> {
            equal(Map.of(
                    HostStateRules.Item.REDUCE_MOTION, "0.0,0.0,0.0",
                    HostStateRules.Item.INCREASE_CONTRAST, "1.0,1"),
                    HostStateRules.parse(null, null, null, null, true, true, null).wanted());
            equal(Map.of(
                    HostStateRules.Item.REDUCE_MOTION, "1.0,1.0,1.0",
                    HostStateRules.Item.INCREASE_CONTRAST, "0.0,0"),
                    HostStateRules.parse(null, null, null, null, false, false, null).wanted());
            equal(EnumSet.of(HostStateRules.Item.REDUCE_MOTION,
                            HostStateRules.Item.INCREASE_CONTRAST),
                    HostStateRules.parse(null, null, null, null, null, null,
                            List.of("reduceMotion", "increaseContrast")).resume());
            rejected("reduceMotion", () ->
                    HostStateRules.parse(null, null, null, null, "true", null, null));
            rejected("increaseContrast", () ->
                    HostStateRules.parse(null, null, null, null, null, 1, null));
        });
        test("follow: changing any one setting behind an item stops it", () -> {
            String full = HostStateRules.FULL_MOTION;
            var applied = new HostStateRules.Memory(false,
                    HostStateRules.REDUCED_MOTION, HostStateRules.REDUCED_MOTION);
            equal(true, HostStateRules.decide(applied, HostStateRules.motion(0, 0.5f, 0), full,
                    full, false).memory().held());
            var contrast = new HostStateRules.Memory(false,
                    HostStateRules.INCREASED_CONTRAST, HostStateRules.INCREASED_CONTRAST);
            equal(true, HostStateRules.decide(contrast, HostStateRules.contrast(1, 0),
                    HostStateRules.STANDARD_CONTRAST, HostStateRules.STANDARD_CONTRAST, false)
                    .memory().held());
        });
        test("follow: medium contrast chosen before the first write is the user's", () -> {
            HostStateRules.Decision decision = HostStateRules.decide(HostStateRules.Memory.NEW,
                    HostStateRules.contrast(0.5f, 0), HostStateRules.STANDARD_CONTRAST,
                    HostStateRules.INCREASED_CONTRAST, false);
            equal(false, decision.write());
            equal(true, decision.memory().held());
        });
        test("languages: order is kept and repeats are dropped", () ->
                equal("zh-Hans-AU,en-AU,de", HostStateRules.languages(
                        List.of("zh-hans-au", "en-AU", "de", "EN-au"))));
        test("languages: only the selected system property must fit in 91 bytes", () -> {
            String exact = "en-x" + "-abcdefgh".repeat(9) + "-abcde";
            String over = exact + "f";
            equal(91, exact.length());
            equal("fr," + over, HostStateRules.languages(List.of("fr", over)));
            HostStateRules.checkSystemLocale(exact, 91);
            rejected("too long", () -> HostStateRules.checkSystemLocale(over, 91));
        });
        test("languages: keep the region override in a canonical tag", () ->
                equal("en-US-u-rg-dezzzz", HostStateRules.languages(
                        List.of("en-us-u-rg-dezzzz", "en-US-u-rg-dezzzz"))));
        test("languages: empty lists and malformed tags are rejected", () -> {
            rejected("non-empty", () -> HostStateRules.languages(List.of()));
            rejected("non-empty", () -> HostStateRules.languages("en-AU"));
            rejected("strings", () -> HostStateRules.languages(Arrays.asList("en", 1)));
            for (String tag : new String[] {"", "en_AU", "en-", "-AU", "en AU", "en,fr"}) {
                rejected("malformed", () -> HostStateRules.languages(List.of(tag)));
            }
            for (String tag : new String[] {"und", "und-AU"}) {
                rejected("no language", () -> HostStateRules.languages(List.of(tag)));
            }
        });

        test("follow: a new instance takes the Mac's value", () -> {
            HostStateRules.Decision decision = decide(HostStateRules.Memory.NEW, LIGHT, DARK);
            equal(true, decision.write());
            equal(HostStateRules.Memory.NEW, decision.memory());
        });
        test("follow: a value that already matches is recorded without a write", () -> {
            HostStateRules.Decision decision = decide(HostStateRules.Memory.NEW, LIGHT, LIGHT);
            equal(false, decision.write());
            equal(followed(LIGHT), decision.memory());
        });
        test("follow: the Mac's next value is written over the one it applied", () ->
                equal(true, decide(followed(DARK), DARK, LIGHT).write()));
        test("follow: the same value again writes nothing", () ->
                equal(false, decide(followed(DARK), DARK, DARK).write()));
        test("configuration: send changes together and leave held or omitted items out", () -> {
            var scale = new HostStateRules.Write("1.0", "1.15");
            var locales = new HostStateRules.Write("en-US", "fr-FR,en-US");
            equal(new HostStateRules.ConfigurationChange(1.15f, "fr-FR,en-US"),
                    HostStateRules.ConfigurationChange.from(Map.of(
                            HostStateRules.Item.FONT_SCALE, scale,
                            HostStateRules.Item.LANGUAGES, locales)));
            equal(new HostStateRules.ConfigurationChange(0, "fr-FR,en-US"),
                    HostStateRules.ConfigurationChange.from(Map.of(
                            HostStateRules.Item.LANGUAGES, locales)));
            equal(new HostStateRules.ConfigurationChange(1.15f, null),
                    HostStateRules.ConfigurationChange.from(Map.of(
                            HostStateRules.Item.FONT_SCALE, scale)));
        });
        test("follow: consecutive font updates use the live value", () -> {
            HostStateRules.Write first = new HostStateRules.Write("1.0", "1.15");
            HostStateRules.Memory applied = first.confirm("1.15");
            checkWrite(applied, "1.15", "1.3", true);
            checkWrite(applied, "1.3", "1.15", false);
            rejected("refused", () -> first.confirm("1.0"));
        });
        test("follow: a third value at readback belongs to Android", () -> {
            HostStateRules.Memory changed = new HostStateRules.Write("1.0", "1.15").confirm("1.3");
            equal(true, changed.held());
            checkWrite(changed, "1.3", "1.0", false);
        });
        test("follow: a change in Android stops the item", () -> {
            HostStateRules.Decision decision = decide(followed(DARK), LIGHT, DARK);
            equal(false, decision.write());
            equal(true, decision.memory().held());
        });
        test("follow: a change that happens to match the new value still stops it", () -> {
            // The user went light while the Mac was dark. The Mac then turned light too.
            HostStateRules.Decision decision = decide(followed(DARK), LIGHT, LIGHT);
            equal(true, decision.memory().held());
        });
        test("follow: a change is noticed even when the request has no value", () ->
                equal(true, decide(followed(DARK), LIGHT, null).memory().held()));
        test("follow: a stopped item stays stopped", () -> {
            HostStateRules.Memory held = decide(followed(DARK), LIGHT, DARK).memory();
            // Android is back on the applied value, and the Mac asks for something else.
            HostStateRules.Decision decision = decide(held, DARK, LIGHT);
            equal(false, decision.write());
            equal(true, decision.memory().held());
        });
        test("follow: a value chosen before the first write is the user's", () -> {
            HostStateRules.Decision decision = decide(HostStateRules.Memory.NEW, DARK, "scheduled");
            equal(false, decision.write());
            equal(true, decision.memory().held());
            equal(false, decide(HostStateRules.Memory.NEW, DARK, null).memory().held());
        });
        test("resume: the Mac's value is written over the user's", () -> {
            HostStateRules.Memory held = new HostStateRules.Memory(true, DARK, DARK);
            HostStateRules.Decision decision =
                    HostStateRules.decide(held, "scheduled", LIGHT, DARK, true);
            equal(true, decision.write());
            equal(false, decision.memory().held());
        });
        test("resume: without a value, the next request is still applied", () -> {
            HostStateRules.Memory held = new HostStateRules.Memory(true, null, null);
            HostStateRules.Memory resumed =
                    HostStateRules.decide(held, DARK, LIGHT, null, true).memory();
            HostStateRules.Decision next = decide(resumed, DARK, LIGHT);
            equal(true, next.write());
            equal(false, next.memory().held());
        });
        test("follow: a value Android rewrote is not written again", () -> {
            HostStateRules.Memory rewritten =
                    new HostStateRules.Memory(false, "en-AU,xx", "en-AU");
            equal(false, decide(rewritten, "en-AU", "en-AU,xx").write());
            equal(true, decide(rewritten, "en-AU", "fr-FR").write());
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    /** A request without resume, on an instance whose factory value is "light". */
    private static HostStateRules.Decision decide(
            HostStateRules.Memory memory, String current, String wanted) {
        return HostStateRules.decide(memory, current, LIGHT, wanted, false);
    }

    private static HostStateRules.Memory followed(String value) {
        return new HostStateRules.Memory(false, value, value);
    }

    private static void checkWrite(HostStateRules.Memory memory, String current, String wanted,
            boolean expected) {
        equal(expected, HostStateRules.decide(memory, current, "1.0", wanted, false).write());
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

    private static void rejected(String message, Body body) throws Exception {
        try {
            body.run();
        } catch (RequestException e) {
            if (e.getMessage().contains(message)) {
                return;
            }
            throw new AssertionError("\"" + message + "\" missing from: " + e.getMessage(), e);
        }
        throw new AssertionError("expected RequestException with \"" + message + "\"");
    }

    private static void equal(Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
