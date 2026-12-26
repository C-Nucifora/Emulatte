package org.local.emulatte.guest;

import java.io.IOException;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** Finds live regions whose text changed between two snapshots. Has no Android types. */
final class A11yAnnouncements {
    /** Speech cannot be skimmed, so this stays far below what one element can hold. */
    static final int MAX_BYTES = 4 << 10;

    record Announcement(String text, boolean assertive) {}

    private Map<Integer, String> mTexts = new HashMap<>();
    private Set<Integer> mWindows = new HashSet<>();

    /** Forgets everything, so that the first snapshot after an unlock announces nothing. */
    void reset() {
        mTexts.clear();
        mWindows.clear();
    }

    interface Sender {
        boolean send(Announcement announcement) throws IOException;
    }

    void send(A11yTree.Snapshot snapshot, Sender sender) throws IOException {
        Map<Integer, String> texts = new HashMap<>();
        Set<Integer> windows = new HashSet<>();
        for (A11yTree.Item window : snapshot.roots()) {
            windows.add(window.id);
            // A message that shows up in a known window is news. A new window is read as a whole.
            if (!collect(window, mWindows.contains(window.id), texts, sender)) {
                return;
            }
        }
        mTexts = texts;
        mWindows = windows;
    }

    private boolean collect(A11yTree.Item item, boolean known, Map<Integer, String> texts,
            Sender sender) throws IOException {
        if (item.node.live != 0) {
            StringBuilder text = new StringBuilder();
            read(item, text);
            String now = A11yTree.prefix(text.toString(), MAX_BYTES);
            texts.put(item.id, now);
            if (known && !now.isEmpty() && !now.equals(mTexts.get(item.id))) {
                if (!sender.send(new Announcement(now, item.node.live == 2))) {
                    return false;
                }
                // A later send may be cancelled. Remember only what reached the Mac.
                mTexts.put(item.id, now);
            }
        }
        for (A11yTree.Item child : item.children) {
            if (!collect(child, known, texts, sender)) {
                return false;
            }
        }
        return true;
    }

    private static void read(A11yTree.Item item, StringBuilder text) {
        if (item.node.isSecret()) {
            return; // Even the number of bullets says something about typing.
        }
        int before = text.length();
        append(text, item.label);
        append(text, item.value);
        append(text, item.state);
        if (text.length() > before) {
            return;
        }
        for (A11yTree.Item child : item.children) {
            // A region inside this one speaks for itself.
            if (child.node.live == 0) {
                read(child, text);
            }
        }
    }

    private static void append(StringBuilder text, String part) {
        if (!A11yTree.isBlank(part) && text.length() < MAX_BYTES) {
            text.append(text.isEmpty() ? "" : " ").append(part);
        }
    }
}
