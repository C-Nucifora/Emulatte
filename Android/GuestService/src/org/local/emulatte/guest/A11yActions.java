package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;

/** The protocol's action names and how sliders use them. Has no Android types. */
final class A11yActions {
    static final String A11Y_FOCUS = "a11yFocus";
    static final String INCREMENT = "increment";
    static final String DECREMENT = "decrement";
    static final String SCROLL_FORWARD = "scrollForward";
    static final String SCROLL_BACKWARD = "scrollBackward";
    /** Internal. The Mac sees increment and decrement instead. */
    static final String SET_PROGRESS = "setProgress";

    private A11yActions() {}

    /** The names to send, in a fixed order for equal input. */
    static List<String> names(A11yNode node, String role) {
        Set<String> found = node.actions;
        List<String> names = new ArrayList<>();
        boolean slider = role.equals("slider");
        for (String name : found) {
            switch (name) {
                case SET_PROGRESS -> { }
                case SCROLL_FORWARD -> names.add(slider ? INCREMENT : name);
                case SCROLL_BACKWARD -> names.add(slider ? DECREMENT : name);
                default -> names.add(name);
            }
        }
        // Compose sliders offer setProgress alone. Views also offer the scroll pair, and leave out
        // the direction that has reached its end.
        if (slider && node.range != null && found.contains(SET_PROGRESS)
                && !found.contains(SCROLL_FORWARD) && !found.contains(SCROLL_BACKWARD)) {
            names.add(INCREMENT);
            names.add(DECREMENT);
        }
        return names;
    }

    /**
     * False for a node whose text the Mac got only in part, because replacing it would lose the
     * rest. False for text with a bullet in it on its way into a password field. The Mac only ever saw
     * bullets there, so a Mac app that edits what it read would replace the password with them.
     */
    static boolean canWrite(String text, A11yNode shown, CharSequence current) {
        if (shown.partial) {
            return false;
        }
        // A queued edit may race an appending writer. Never replace a value we could not send.
        if (current != null && (current.length() > A11yTree.MAX_STRING_BYTES
                || A11yTree.prefix(current.toString(), A11yTree.MAX_STRING_BYTES).length() != current.length())) {
            return false;
        }
        return !shown.isSecret() || text.indexOf('\u2022') < 0;
    }

    /** One twentieth of the range, which is the step Android's own SeekBar takes. */
    static float step(float min, float max, float current, boolean whole, boolean up) {
        float step = (max - min) / 20;
        if (whole) {
            step = Math.max(1, Math.round(step));
        }
        return Math.min(max, Math.max(min, current + (up ? step : -step)));
    }

    /** Match against the refreshed paragraph without letting an edit redirect an old action. */
    static boolean clickLink(A11yNode shown, A11yNode current, long id) {
        if (id < 1 || id > shown.offeredLinks || id > current.links.size()
                || shown.isSecret() || current.isSecret() || !current.enabled || !current.visible
                || !shown.text.equals(current.text)) {
            return false;
        }
        A11yNode.InlineLink old = shown.links.get((int) id - 1);
        A11yNode.InlineLink fresh = current.links.get((int) id - 1);
        if (old.start() != fresh.start() || old.end() != fresh.end()) {
            return false;
        }
        return fresh.click().getAsBoolean();
    }

    /** Android's standard actions have IDs below 0x02000000. All others are custom. */
    static boolean isCustom(int id, CharSequence label) {
        return (id >>> 24) > 1 && label != null && !label.toString().isBlank();
    }
}
