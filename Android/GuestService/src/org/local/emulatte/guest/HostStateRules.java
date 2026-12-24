package org.local.emulatte.guest;

import java.nio.charset.StandardCharsets;
import java.util.EnumMap;
import java.util.EnumSet;
import java.util.IllformedLocaleException;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Parsing and the follow rule for host.state. No Android classes, so the host tests can run them.
 *
 * <p>Every value is compared as a string: "light" or "dark", "12" or "24", a float, language tags
 * joined by commas, or the settings behind one item joined by commas.
 */
final class HostStateRules {
    /** The range of Android's own font size setting. */
    static final double MIN_FONT_SCALE = 0.85;
    static final double MAX_FONT_SCALE = 2.0;

    /** Reduce Motion is all three animation scales: 0 when on, 1 when off. */
    static final String REDUCED_MOTION = motion(0, 0, 0);
    static final String FULL_MOTION = motion(1, 1, 1);
    /** Increase Contrast is the contrast level and high contrast text. */
    static final String INCREASED_CONTRAST = contrast(1, 1);
    static final String STANDARD_CONTRAST = contrast(0, 0);

    private HostStateRules() {}

    /** In the order they are applied. The name is both the request field and the reply value. */
    enum Item {
        APPEARANCE("appearance"),
        HOUR24("hour24"),
        FONT_SCALE("fontScale"),
        LANGUAGES("languages"),
        REDUCE_MOTION("reduceMotion"),
        INCREASE_CONTRAST("increaseContrast");

        final String field;

        Item(String field) {
            this.field = field;
        }

        static Item named(Object name) throws RequestException {
            for (Item item : values()) {
                if (item.field.equals(name)) {
                    return item;
                }
            }
            throw new RequestException("resume holds an unknown item");
        }
    }

    record Request(Map<Item, String> wanted, Set<Item> resume) {}

    /**
     * What the guest remembers about one item. {@code requested} is the last value it wrote for the
     * Mac, {@code applied} is what Android reported afterwards, and both are null before that.
     */
    record Memory(boolean held, String requested, String applied) {
        static final Memory NEW = new Memory(false, null, null);
    }

    /** The memory to keep, and whether to write the wanted value and then remember the result. */
    record Decision(Memory memory, boolean write) {}

    record Write(String previous, String wanted) {
        Memory confirm(String current) throws RequestException {
            if (current.equals(previous)) {
                throw new RequestException("Android refused the change");
            }
            // A different value can be a user edit that raced the write. Leave it alone.
            return new Memory(!current.equals(wanted), wanted, current);
        }
    }

    /** Android leaves the current font scale alone when a configuration delta contains zero. */
    record ConfigurationChange(float fontScale, String languages) {
        static ConfigurationChange from(Map<Item, Write> writes) {
            Write scale = writes.get(Item.FONT_SCALE);
            Write languages = writes.get(Item.LANGUAGES);
            return new ConfigurationChange(scale == null ? 0 : Float.parseFloat(scale.wanted()),
                    languages == null ? null : languages.wanted());
        }
    }

    /**
     * Takes raw JSON values, with arrays as lists, or null for a missing field. Checks all of them
     * before anything changes.
     */
    static Request parse(Object appearance, Object hour24, Object fontScale, Object languages,
            Object reduceMotion, Object increaseContrast, Object resume) throws RequestException {
        Map<Item, String> wanted = new EnumMap<>(Item.class);
        if (appearance != null) {
            if (!appearance.equals("light") && !appearance.equals("dark")) {
                throw new RequestException("appearance must be light or dark");
            }
            wanted.put(Item.APPEARANCE, (String) appearance);
        }
        if (hour24 != null) {
            wanted.put(Item.HOUR24, flag(Item.HOUR24, hour24) ? "24" : "12");
        }
        if (reduceMotion != null) {
            wanted.put(Item.REDUCE_MOTION,
                    flag(Item.REDUCE_MOTION, reduceMotion) ? REDUCED_MOTION : FULL_MOTION);
        }
        if (increaseContrast != null) {
            wanted.put(Item.INCREASE_CONTRAST, flag(Item.INCREASE_CONTRAST, increaseContrast)
                    ? INCREASED_CONTRAST : STANDARD_CONTRAST);
        }
        if (fontScale != null) {
            if (!(fontScale instanceof Number number)) {
                throw new RequestException("fontScale must be a number");
            }
            double scale = number.doubleValue();
            // Written this way so that NaN is rejected too.
            if (!(scale >= MIN_FONT_SCALE && scale <= MAX_FONT_SCALE)) {
                throw new RequestException("fontScale is outside "
                        + MIN_FONT_SCALE + ".." + MAX_FONT_SCALE);
            }
            wanted.put(Item.FONT_SCALE, Float.toString((float) scale));
        }
        if (languages != null) {
            wanted.put(Item.LANGUAGES, languages(languages));
        }
        Set<Item> resumed = EnumSet.noneOf(Item.class);
        if (resume != null) {
            if (!(resume instanceof List<?> names)) {
                throw new RequestException("resume must be an array");
            }
            for (Object name : names) {
                resumed.add(Item.named(name));
            }
        }
        return new Request(wanted, resumed);
    }

    private static boolean flag(Item item, Object value) throws RequestException {
        if (value instanceof Boolean flag) {
            return flag;
        }
        throw new RequestException(item.field + " must be a boolean");
    }

    /** The window, transition and animator scales. */
    static String motion(float window, float transition, float animator) {
        return window + "," + transition + "," + animator;
    }

    /** {@code contrast_level} and {@code high_text_contrast_enabled}. */
    static String contrast(float level, int highContrastText) {
        return level + "," + highContrastText;
    }

    /** Canonical BCP 47 tags in order, without repeats, joined by commas. */
    static String languages(Object value) throws RequestException {
        if (!(value instanceof List<?> list) || list.isEmpty()) {
            throw new RequestException("languages must be a non-empty array");
        }
        Set<String> tags = new LinkedHashSet<>();
        for (Object entry : list) {
            if (!(entry instanceof String tag)) {
                throw new RequestException("languages must hold strings");
            }
            Locale locale;
            try {
                locale = new Locale.Builder().setLanguageTag(tag).build();
            } catch (IllformedLocaleException e) {
                throw new RequestException("languages holds a malformed tag");
            }
            if (locale.getLanguage().isEmpty()) {
                throw new RequestException("languages holds a tag with no language");
            }
            tags.add(locale.toLanguageTag());
        }
        return String.join(",", tags);
    }

    static void checkSystemLocale(String tag, int propertyBytes) throws RequestException {
        if (tag.getBytes(StandardCharsets.UTF_8).length > propertyBytes) {
            throw new RequestException("language tag is too long for Android's system locale");
        }
    }

    /**
     * Decides what to do with one item. An item stops following once Android no longer has what the
     * guest last applied, and stays that way until the Mac resumes it. Before the first write, a
     * value away from Android's default counts as the user's choice too.
     *
     * @param current what Android has now
     * @param factory what a new Android instance has
     * @param wanted the Mac's value, or null if the request has none
     */
    static Decision decide(
            Memory memory, String current, String factory, String wanted, boolean resume) {
        if (resume) {
            // Adopt what Android has, so that it does not read as the user's choice.
            memory = new Memory(false, null, current);
        }
        if (memory.held()) {
            return new Decision(memory, false);
        }
        boolean changedInAndroid = memory.applied() != null
                ? !current.equals(memory.applied())
                : wanted != null && !current.equals(factory) && !current.equals(wanted);
        if (changedInAndroid) {
            return new Decision(new Memory(true, memory.requested(), memory.applied()), false);
        }
        if (wanted == null) {
            return new Decision(memory, false);
        }
        if (current.equals(wanted)) {
            return new Decision(new Memory(false, wanted, current), false);
        }
        // Android can store something other than what it was given. Writing that again would
        // only restart activities.
        return new Decision(memory, !wanted.equals(memory.requested()));
    }
}
