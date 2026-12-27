package org.local.emulatte.guest;

import java.io.DataOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.List;

/**
 * Encodes snapshots and announcements. Writes text itself because {@code org.json} is not on the
 * host, where the tests run.
 */
final class A11yJson {
    static final int CHUNK_CHARS = 8 << 10;
    private final StringBuilder mOut = new StringBuilder();
    private boolean mSnapshot;
    private A11yBudget.Read mRoom;
    private static final class Full extends RuntimeException {
        private static final long serialVersionUID = 1L;
    }
    private final List<byte[]> mParts = new ArrayList<>();
    private int mBytes;
    private Hint mHint;

    /** The exact UTF-8 slice added to a single part for this transition. */
    private record Hint(int part, int start, int end) {}

    private A11yJson() {}

    /** Only these UTF-8 bytes need to live through a blocked write. */
    record Body(List<byte[]> parts, int bytes, Hint hint) {
        boolean hasPreviousField() {
            return hint != null;
        }

        /** Compare screen contents. Removing a one-frame transition must not cause a new frame. */
        byte[] digest() {
            try {
                MessageDigest digest = MessageDigest.getInstance("SHA-256");
                for (int i = 0; i < parts.size(); i++) {
                    byte[] part = parts.get(i);
                    if (hint != null && i == hint.part()) {
                        digest.update(part, 0, hint.start());
                        digest.update(part, hint.end(), part.length - hint.end());
                    } else {
                        digest.update(part);
                    }
                }
                return digest.digest();
            } catch (NoSuchAlgorithmException e) {
                throw new AssertionError(e);
            }
        }

        void write(OutputStream out, long seq) throws IOException {
            byte[] prefix = prefix(seq).getBytes(StandardCharsets.UTF_8);
            new DataOutputStream(out).writeInt(prefix.length + bytes + 1);
            out.write(prefix);
            for (byte[] part : parts) {
                out.write(part);
            }
            out.write('}');
            out.flush();
        }
    }

    record Encoded(A11yTree.Snapshot snapshot, Body data) {
        /** Only host tests need the entire text. */
        String body() {
            StringBuilder text = new StringBuilder();
            for (byte[] part : data.parts()) {
                text.append(new String(part, StandardCharsets.UTF_8));
            }
            return text.toString();
        }
    }

    static String body(A11yTree.Snapshot snapshot) {
        return encode(snapshot, GuestLimits.REPLY_BYTES).body();
    }

    /** Encode once in small pieces. Leave out the last nodes if the frame would not fit. */
    static Encoded encode(A11yTree.Snapshot snapshot, int limit) {
        return encode(snapshot, limit, null);
    }

    static Encoded encode(A11yTree.Snapshot snapshot, int limit, A11yBudget.Read room) {
        return encode(snapshot, limit, room, 0);
    }

    static Encoded encode(A11yTree.Snapshot snapshot, int limit, A11yBudget.Read room,
            int previousField) {
        A11yJson json = new A11yJson();
        json.mSnapshot = true;
        json.mRoom = room;
        json.ids("\"roots\":", snapshot.roots());
        json.mOut.append(",\"focus\":").append(snapshot.focus())
                .append(",\"truncated\":").append(snapshot.truncated()).append(",\"nodes\":[");
        // Losing focus on a second pass can replace a short ID with null.
        int overhead = snapshot(Long.MAX_VALUE, "null]").length();
        int buffered = json.bytes(0);
        for (int i = 0; i < snapshot.nodes().size(); i++) {
            int start = json.mOut.length();
            int before = json.mBytes;
            if (i != 0) {
                json.mOut.append(',');
            }
            try {
                A11yTree.Item item = snapshot.nodes().get(i);
                json.node(item, !snapshot.truncated() && snapshot.focus() != null
                        && snapshot.focus() == item.id ? previousField : 0);
                buffered = before == json.mBytes ? buffered + json.bytes(start) : json.bytes(0);
                int size = overhead + json.mBytes + buffered;
                if (size > limit || (room != null && !room.frame(size))) {
                    throw new Full();
                }
                if (json.mOut.length() >= CHUNK_CHARS) {
                    json.flush();
                    buffered = 0;
                }
            } catch (Full full) {
                json.mParts.clear();
                // Never drop a node to make room for a typing hint.
                if (json.mHint != null) {
                    return encode(snapshot, limit, room);
                }
                return encode(snapshot.first(i), limit, room);
            }
        }
        json.mOut.append(']');
        json.flush();
        return new Encoded(snapshot, new Body(json.mParts, json.mBytes, json.mHint));
    }

    private void flush() {
        if (mRoom != null && !mRoom.frame(mBytes + bytes(0))) {
            throw new Full();
        }
        byte[] bytes = mOut.toString().getBytes(StandardCharsets.UTF_8);
        mBytes += bytes.length;
        mParts.add(bytes);
        mOut.setLength(0);
    }

    private int bytes(int start) {
        int bytes = 0;
        for (int i = start; i < mOut.length(); i++) {
            char c = mOut.charAt(i);
            bytes += c < 0x80 ? 1 : c < 0x800 || Character.isSurrogate(c) ? 2 : 3;
        }
        return bytes;
    }

    private static String prefix(long seq) {
        return "{\"v\":1,\"ok\":true,\"event\":\"snapshot\",\"seq\":" + seq + ",";
    }

    static String snapshot(long seq, String body) {
        return prefix(seq) + body + "}";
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

    private void node(A11yTree.Item item, int previousField) {
        A11yNode node = item.node;
        mOut.append("{\"id\":").append(item.id);
        if (previousField > 0) {
            // Measure the current chunk once, including any malformed UTF-16 that
            // the encoder replaces. The hint itself is ASCII and never splits.
            int start = mOut.toString().getBytes(StandardCharsets.UTF_8).length;
            int before = mOut.length();
            count("previousField", previousField);
            mHint = new Hint(mParts.size(), start, start + mOut.length() - before);
        }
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
            if (mOut.length() >= CHUNK_CHARS) {
                flush();
            }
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
            if (mSnapshot && mOut.length() >= CHUNK_CHARS && !Character.isLowSurrogate(c)) {
                flush();
            }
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
