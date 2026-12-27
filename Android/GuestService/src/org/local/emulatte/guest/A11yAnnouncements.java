package org.local.emulatte.guest;

import java.io.IOException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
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
        mTexts = new HashMap<>();
        mWindows = new HashSet<>();
    }

    interface Sender {
        boolean send(Announcement announcement) throws IOException;
    }

    private record Change(int id, Announcement message) {}

    /** Detached from the view tree so a slow receiver holds only the words it needs. */
    static final class Update {
        private final Map<Integer, String> texts = new HashMap<>();
        private final Set<Integer> windows = new HashSet<>();
        private final List<Change> changes = new ArrayList<>();
        private long bytes;

        long bytes() {
            return bytes;
        }
    }

    Update prepare(A11yTree.Snapshot snapshot) {
        Update update = new Update();
        for (A11yTree.Item window : snapshot.roots()) {
            update.windows.add(window.id);
            collect(window, mWindows.contains(window.id), update);
        }
        return update;
    }

    void send(A11yTree.Snapshot snapshot, Sender sender) throws IOException {
        send(prepare(snapshot), sender);
    }

    void send(Update update, Sender sender) throws IOException {
        boolean sending = true;
        for (Change change : update.changes) {
            sending = sending && sender.send(change.message());
            if (!sending) {
                // Retry unsent changes. Do not keep accumulating old regions on cancellations.
                update.texts.remove(change.id());
            }
        }
        mTexts = update.texts;
        mWindows = update.windows;
    }

    private void collect(A11yTree.Item item, boolean known, Update update) {
        if (item.node.live != 0) {
            StringBuilder text = new StringBuilder();
            read(item, text);
            String now = A11yTree.prefix(text.toString(), MAX_BYTES);
            update.texts.put(item.id, now);
            update.bytes += 192L + 2L * now.length();
            if (known && !now.isEmpty() && !now.equals(mTexts.get(item.id))) {
                update.changes.add(new Change(item.id, new Announcement(now, item.node.live == 2)));
            }
        }
        for (A11yTree.Item child : item.children) {
            collect(child, known, update);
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
        if (!A11yTree.isBlank(part) && text.length() < MAX_BYTES) {
            text.append(text.isEmpty() ? "" : " ").append(part);
        }
    }
}
