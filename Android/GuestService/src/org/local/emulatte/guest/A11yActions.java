package org.local.emulatte.guest;

import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Objects;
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

    /** Keep no framework objects, span callbacks or children between reads. */
    record Target(A11yNode.Key key, int connection, boolean secret, boolean partial,
            boolean editable, byte[] paragraph, int[] ranges, Object watch, A11yRead read) {
        static Target from(A11yNode node, int connection) {
            return from(node, connection, null);
        }

        static Target from(A11yNode node, int connection, Object watch) {
            return from(node, connection, watch, null);
        }

        static Target from(A11yNode node, int connection, Object watch, A11yRead read) {
            int[] ranges = null;
            if (!node.isSecret() && node.offeredLinks != 0) {
                ranges = new int[2 * node.offeredLinks];
                for (int i = 0; i < node.offeredLinks; i++) {
                    A11yNode.InlineLink link = node.links.get(i);
                    ranges[2 * i] = link.start();
                    ranges[2 * i + 1] = link.end();
                }
            }
            boolean editable = node.editable && node.enabled && node.visible
                    && !node.dataSensitive && !node.missingChildren;
            return new Target(node.key, connection, node.isSecret(), node.partial, editable,
                    fingerprint(node, node.offeredLinks), ranges, watch, read);
        }

        // Eligibility for an early read does not change the action or link identity.
        Object focusSession() {
            return editable && !secret && !partial && connection >= 0 && read != null
                    ? read.focusSession() : null;
        }

        boolean current() {
            return read == null || read.editorCurrent();
        }

        // A repeated read of the same target can finish during refresh. Check both
        // reads against the live editor instead of comparing their object identities.
        @Override public boolean equals(Object other) {
            return other instanceof Target that && watch == that.watch && key.equals(that.key)
                    && connection == that.connection && secret == that.secret && partial == that.partial
                    && Arrays.equals(paragraph, that.paragraph) && Arrays.equals(ranges, that.ranges);
        }

        @Override public int hashCode() {
            return Objects.hash(key, connection, secret, partial, Arrays.hashCode(paragraph),
                    Arrays.hashCode(ranges), watch);
        }

        int links() {
            return ranges == null ? 0 : ranges.length / 2;
        }
    }

    /** Chromium can expose a link by role alone. Its label can hide the entire text. */
    private static byte[] fingerprint(A11yNode node, int links) {
        if (node.isSecret()) {
            return null;
        }
        boolean webLink = node.webRole.equals("link") && A11yRole.of(node).equals("link");
        if (!webLink && node.wholeLink == null && links == 0) {
            return null;
        }
        try {
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            int units = length(node.text);
            if (webLink) {
                units = Math.max(units, Math.max(length(node.description), length(node.title)));
            }
            byte[] block = new byte[2 * Math.min(4096, units)];
            update(digest, node.text, block);
            if (webLink) {
                update(digest, -1); // A span would start at a nonnegative offset.
                update(digest, node.description, block);
                update(digest, node.title, block);
                update(digest, node.links.size()); // Refresh checks only the previously offered spans.
            }
            if (node.wholeLink != null) {
                update(digest, node.wholeLink, block);
            }
            for (int i = 0; i < links; i++) {
                update(digest, node.links.get(i), block);
            }
            return digest.digest();
        } catch (NoSuchAlgorithmException e) {
            throw new AssertionError(e);
        }
    }

    private static void update(MessageDigest digest, A11yNode.InlineLink link, byte[] block) {
        update(digest, link.start());
        update(digest, link.end());
        update(digest, link.spanId());
        update(digest, link.url(), block);
    }

    private static void update(MessageDigest digest, int value) {
        for (int shift = 24; shift >= 0; shift -= 8) {
            digest.update((byte) (value >>> shift));
        }
    }

    private static int length(String text) {
        return text == null ? 0 : text.length();
    }

    private static void update(MessageDigest digest, String text, byte[] block) {
        if (text == null) {
            update(digest, -1);
            return;
        }
        update(digest, text.length());
        int used = 0;
        for (int i = 0; i < text.length(); i++) {
            char unit = text.charAt(i);
            block[used++] = (byte) (unit >>> 8);
            block[used++] = (byte) unit;
            if (used == block.length) {
                digest.update(block);
                used = 0;
            }
        }
        digest.update(block, 0, used);
    }

    static boolean sameLinks(Target shown, A11yNode current) {
        if (shown.paragraph() == null) {
            // An editor can report Chromium's link role but still act as a field.
            return !A11yRole.of(current).equals("link");
        }
        return current.links.size() >= shown.links()
                && Arrays.equals(shown.paragraph(), fingerprint(current, shown.links()));
    }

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
    static boolean canWrite(String text, Target shown, CharSequence current) {
        return !shown.partial() && fitsValue(current)
                && (!shown.secret() || text.indexOf('\u2022') < 0);
    }

    /** A value that fit in the snapshot may have grown before the action. */
    static boolean fitsValue(CharSequence current) {
        return current == null || (current.length() <= A11yTree.MAX_STRING_BYTES
                && A11yTree.prefix(current.toString(), A11yTree.MAX_STRING_BYTES).length()
                        == current.length());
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
    static boolean clickLink(Target shown, A11yNode current, long id) {
        if (id < 1 || id > shown.links() || id > current.links.size()
                || shown.secret() || current.isSecret() || !current.enabled || !current.visible
                || !sameLinks(shown, current)) {
            return false;
        }
        int at = 2 * ((int) id - 1);
        A11yNode.InlineLink fresh = current.links.get((int) id - 1);
        if (shown.ranges()[at] != fresh.start() || shown.ranges()[at + 1] != fresh.end()) {
            return false;
        }
        return shown.current() && fresh.click().getAsBoolean();
    }

    /** Android's standard actions have IDs below 0x02000000. All others are custom. */
    static boolean isCustom(int id, CharSequence label) {
        return (id >>> 24) > 1 && label != null && !label.toString().isBlank();
    }
}
