package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** Finds live regions whose text changed between two snapshots. Has no Android types. */
final class A11yAnnouncements {
    record Announcement(String text, boolean assertive) {}

    private Map<Integer, String> mTexts = new HashMap<>();
    private Set<Integer> mWindows = new HashSet<>();

    /** Forgets everything, so that the first snapshot after an unlock announces nothing. */
    void reset() {
        mTexts.clear();
        mWindows.clear();
    }

    List<Announcement> update(A11yTree.Snapshot snapshot) {
        Map<Integer, String> texts = new HashMap<>();
        Set<Integer> windows = new HashSet<>();
        List<Announcement> found = new ArrayList<>();
        for (A11yTree.Item window : snapshot.roots()) {
            windows.add(window.id);
            // A message that shows up in a known window is news. A new window is read as a whole.
            collect(window, mWindows.contains(window.id), texts, found);
        }
        mTexts = texts;
        mWindows = windows;
        return found;
    }

    private void collect(A11yTree.Item item, boolean known, Map<Integer, String> texts,
            List<Announcement> found) {
        if (item.node.live != 0) {
            StringBuilder text = new StringBuilder();
            read(item, text);
            String now = A11yTree.prefix(text.toString());
            texts.put(item.id, now);
            if (known && !now.isEmpty() && !now.equals(mTexts.get(item.id))) {
                found.add(new Announcement(now, item.node.live == 2));
            }
        }
        for (A11yTree.Item child : item.children) {
            collect(child, known, texts, found);
        }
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
        if (!A11yTree.isBlank(part) && text.length() < A11yTree.MAX_STRING_BYTES) {
            text.append(text.isEmpty() ? "" : " ").append(part);
        }
    }
}
