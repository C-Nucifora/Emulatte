package org.local.emulatte.guest;

import java.util.List;

/**
 * Encodes snapshots and announcements. Writes text itself because {@code org.json} is not on the
 * host, where the tests run.
 */
final class A11yJson {
    private final StringBuilder mOut = new StringBuilder();

    private A11yJson() {}

    /**
     * {@code body} has the parts of a snapshot that say whether it differs from the one before.
     * {@code snapshot} has the nodes in it.
     */
    record Encoded(A11yTree.Snapshot snapshot, String body) {}

    static String body(A11yTree.Snapshot snapshot) {
        return encode(snapshot, GuestLimits.REPLY_BYTES).body();
    }

    /**
     * Leaves out the last nodes if the whole reply would exceed {@code limit} bytes of UTF-8. The
     * text budget normally prevents that. The Mac drops a watch that sends a larger frame.
     */
    static Encoded encode(A11yTree.Snapshot snapshot, int limit) {
        A11yJson json = new A11yJson();
        json.ids("\"roots\":", snapshot.roots());
        json.mOut.append(",\"focus\":").append(snapshot.focus())
                .append(",\"truncated\":").append(snapshot.truncated()).append(",\"nodes\":[");
        // A second pass without the last nodes can lose its focus, and null is longer than an ID.
        int bytes = snapshot(Long.MAX_VALUE, "null]").length() + json.bytes(0);
        for (int i = 0; i < snapshot.nodes().size(); i++) {
            int start = json.mOut.length();
            json.separate();
            json.node(snapshot.nodes().get(i));
            bytes += json.bytes(start);
            if (bytes > limit) {
                return encode(snapshot.first(i), limit);
            }
        }
        return new Encoded(snapshot, json.mOut.append(']').toString());
    }

    /** The UTF-8 size of what follows {@code start}, without encoding it. */
    private int bytes(int start) {
        int bytes = 0;
        for (int i = start; i < mOut.length(); i++) {
            char c = mOut.charAt(i);
            // Two halves of a pair take four bytes. A lone half becomes a question mark.
            bytes += c < 0x80 ? 1 : c < 0x800 || Character.isSurrogate(c) ? 2 : 3;
        }
        return bytes;
    }

    static String snapshot(long seq, String body) {
        return "{\"v\":1,\"ok\":true,\"event\":\"snapshot\",\"seq\":" + seq + "," + body + "}";
    }

    static String announce(A11yAnnouncements.Announcement announcement) {
        A11yJson json = new A11yJson();
        json.mOut.append("{\"v\":1,\"ok\":true,\"event\":\"announce\"");
        json.string("text", announcement.text());
        json.string("priority", announcement.assertive() ? "high" : "low");
        return json.mOut.append('}').toString();
    }

    static String event(String name) {
        return "{\"v\":1,\"ok\":true,\"event\":\"" + name + "\"}";
    }

    private void node(A11yTree.Item item) {
        A11yNode node = item.node;
        mOut.append("{\"id\":").append(item.id);
        string("role", item.role);
        mOut.append(",\"bounds\":[").append(item.left).append(',').append(item.top).append(',')
                .append(item.right).append(',').append(item.bottom).append(']');
        ids(",\"children\":", item.children);
        string("label", item.label);
        string("value", item.value);
        string("hint", item.hint);
        string("state", item.state);
        string("help", item.help);
        string("error", item.error);
        string("roleDescription", item.roleDescription);
        count("labeledBy", item.labeledBy);
        links(item);
        flag("heading", node.heading && !node.isSecret());
        string("paneTitle", item.paneTitle);
        string("containerTitle", item.containerTitle);
        if (!node.enabled) {
            mOut.append(",\"enabled\":false");
        }
        flag("truncated", item.truncated);
        flag("focused", node.focused);
        flag("selected", node.selected);
        flag("password", node.isSecret());
        if (node.checkable) {
            mOut.append(",\"checked\":").append(node.checked);
        }
        if (node.expanded != A11yNode.UNKNOWN) {
            mOut.append(",\"expanded\":").append(node.expanded != 0);
        }
        if (node.range != null) {
            range(node.range);
        }
        if (item.role.equals("list") || item.role.equals("grid") || item.role.equals("tabs")) {
            count("rows", node.rows);
            count("columns", node.columns);
        }
        string("header", item.header);
        if (node.item) {
            count("rowHeader", item.rowHeader);
            count("columnHeader", item.columnHeader);
            count("row", node.row);
            count("column", node.column);
            count("rowSpan", node.rowSpan);
            count("columnSpan", node.columnSpan);
        }
        if (item.selection != null) {
            mOut.append(",\"selection\":[").append(item.selection[0]).append(',')
                    .append(item.selection[1]).append(']');
        }
        if (node.live != 0) {
            string("live", node.live == 2 ? "assertive" : "polite");
        }
        if (!item.actions.isEmpty() || !item.customActions.isEmpty()) {
            actions(item);
        }
        mOut.append('}');
    }

    /** Spans index Android's UTF-16 text. Never move a partial link onto different words. */
    private void links(A11yTree.Item item) {
        if (item.value == null || item.node.isSecret()) {
            return;
        }
        boolean started = false;
        for (int i = 0; i < item.node.offeredLinks; i++) {
            A11yNode.InlineLink link = item.node.links.get(i);
            if (link.end() > item.value.length() || splitsPair(item.value, link.start())
                    || splitsPair(item.value, link.end())) {
                continue;
            }
            if (!started) {
                mOut.append(",\"links\":[");
                started = true;
            }
            separate();
            mOut.append("{\"start\":").append(link.start()).append(",\"end\":").append(link.end())
                    .append(",\"action\":").append(i + 1).append('}');
        }
        if (started) {
            mOut.append(']');
        }
    }

    private static boolean splitsPair(String text, int offset) {
        return offset > 0 && offset < text.length()
                && Character.isSurrogatePair(text.charAt(offset - 1), text.charAt(offset));
    }

    private void actions(A11yTree.Item item) {
        mOut.append(",\"actions\":[");
        for (String action : item.actions) {
            separate();
            quote(action);
        }
        for (A11yNode.CustomAction action : item.customActions) {
            separate();
            mOut.append("{\"id\":").append(action.id());
            string("label", action.label());
            mOut.append('}');
        }
        mOut.append(']');
    }

    private void range(A11yNode.Range range) {
        // JSON has no infinity, which Android uses for a range with an open end.
        if (Float.isFinite(range.min()) && Float.isFinite(range.max())
                && Float.isFinite(range.current())) {
            mOut.append(",\"range\":{\"min\":").append(range.min())
                    .append(",\"max\":").append(range.max())
                    .append(",\"current\":").append(range.current()).append('}');
        }
    }

    private void ids(String name, List<A11yTree.Item> items) {
        mOut.append(name).append('[');
        for (A11yTree.Item item : items) {
            separate();
            mOut.append(item.id);
        }
        mOut.append(']');
    }

    private void flag(String name, boolean value) {
        if (value) {
            mOut.append(",\"").append(name).append("\":true");
        }
    }

    /** Android uses -1 for a count or place it does not know. */
    private void count(String name, int value) {
        if (value >= 0) {
            mOut.append(",\"").append(name).append("\":").append(value);
        }
    }

    private void string(String name, String value) {
        if (value != null) {
            mOut.append(",\"").append(name).append("\":");
            quote(value);
        }
    }

    private void quote(String value) {
        mOut.append('"');
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c == '"' || c == '\\') {
                mOut.append('\\').append(c);
            } else if (c < 0x20) {
                // A formatter would allocate hundreds of bytes for each one.
                mOut.append("\\u00").append(Character.forDigit(c >> 4, 16))
                        .append(Character.forDigit(c & 0xf, 16));
            } else {
                mOut.append(c);
            }
        }
        mOut.append('"');
    }

    private void separate() {
        if (mOut.charAt(mOut.length() - 1) != '[') {
            mOut.append(',');
        }
    }
}
