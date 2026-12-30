package org.local.emulatte.guest;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.function.ToIntFunction;

/**
 * Turns what Android reported for one display into the tree the Mac gets. Prunes, applies the
 * limits and hides passwords. Has no Android types.
 */
final class A11yTree {
    /** The lab measured 1,348 ms at 6,000 views. Aim for 650 ms per read. */
    static final int MAX_NODES = 2_500;
    /** The reader stops at 100 levels of views. The window is one more. */
    static final int MAX_DEPTH = 101;
    /** What the Mac keeps of one string. */
    static final int MAX_STRING_BYTES = 16 << 10;
    /**
     * All text in one snapshot. The Mac accepts frames up to 16 MiB. JSON can turn one byte into
     * six, so without this a few hundred long strings could exceed that.
     */
    static final int MAX_TEXT_BYTES = 1 << 20;

    /** What one custom action costs besides its label. */
    private static final int CUSTOM_ACTION_BYTES = 40;

    /** One node as sent. */
    static final class Item {
        int id;
        /** Prior ID only when this watch replaced a link on the same connected view. */
        int replacedLink;
        A11yActions.Target target;
        final A11yNode node;
        final List<Item> children = new ArrayList<>();
        String role;
        boolean truncated;
        String label;
        String paneTitle;
        String containerTitle;
        String value;
        String hint;
        String state;
        String help;
        String error;
        String roleDescription;
        int labeledBy = A11yNode.UNKNOWN;
        String header;
        int rowHeader = A11yNode.UNKNOWN;
        int columnHeader = A11yNode.UNKNOWN;
        int left;
        int top;
        int right;
        int bottom;
        /** Null unless this is a text field with a known selection. */
        int[] selection;
        List<String> actions;
        final List<A11yNode.CustomAction> customActions = new ArrayList<>();

        Item(A11yNode node) {
            this.node = node;
        }
    }

    /** {@code nodes} is in pre-order. {@code focus} is null if nothing here has input focus. */
    record Snapshot(List<Item> roots, List<Item> nodes, Integer focus, boolean truncated) {
        /**
         * Only the first nodes, and no reference to another one. A parent comes before its
         * children, so none of these loses its parent. This changes the items themselves.
         */
        Snapshot first(int count) {
            List<Item> kept = new ArrayList<>(nodes.subList(0, count));
            Set<Integer> ids = new HashSet<>();
            kept.forEach(item -> ids.add(item.id));
            for (Item item : kept) {
                item.children.removeIf(child -> !ids.contains(child.id));
                item.labeledBy = ids.contains(item.labeledBy) ? item.labeledBy : A11yNode.UNKNOWN;
                item.rowHeader = ids.contains(item.rowHeader) ? item.rowHeader : A11yNode.UNKNOWN;
                item.columnHeader = ids.contains(item.columnHeader)
                        ? item.columnHeader : A11yNode.UNKNOWN;
            }
            return new Snapshot(roots.stream().filter(root -> ids.contains(root.id)).toList(),
                    kept, ids.contains(focus) ? focus : null, true);
        }
    }

    private final A11yIds mIds;
    private final List<Item> mItems = new ArrayList<>();
    private int mTextBytes;
    private boolean mTruncated;

    private A11yTree(A11yIds ids, boolean truncated) {
        mIds = ids;
        mTruncated = truncated;
    }

    /** {@code cut} says that the reader already left something out. */
    static Snapshot build(List<A11yNode> windows, A11yIds ids, boolean cut) {
        return build(windows, ids, cut, item -> ids.of(item.node.key));
    }

    static Snapshot build(List<A11yNode> windows, A11yIds ids, boolean cut,
            ToIntFunction<A11yTree.Item> number) {
        A11yOrder.apply(windows);
        A11yTree tree = new A11yTree(ids, cut);
        List<Item> roots = new ArrayList<>();
        // A late mark can change masking even in an earlier window.
        windows.forEach(tree::rememberPasswords);
        for (A11yNode window : windows) {
            tree.add(window, roots, 1);
        }
        // Offered links are known now. Assign final numbers before resolving any references.
        boolean hasLabels = false;
        for (Item item : tree.mItems) {
            item.id = number.applyAsInt(item);
            hasLabels |= item.node.labeledBy != null;
        }
        if (hasLabels) {
            tree.resolveLabels();
        }
        for (Item item : tree.mItems) {
            if (isTable(item)) {
                resolveHeaders(item);
            }
        }
        tree.describeDetails();
        return new Snapshot(roots, tree.mItems, focus(roots), tree.mTruncated);
    }

    private void rememberPasswords(A11yNode node) {
        if (node.hasPasswordSignal()) {
            mIds.markSecret(node.mark);
        }
        for (A11yNode child : node.children) {
            rememberPasswords(child);
        }
    }

    /** Resolve only against views that survived visibility checks and password pruning. */
    private void resolveLabels() {
        Map<A11yNode.Key, Item> visible = new HashMap<>();
        for (Item item : mItems) {
            if (!item.node.isSecret() && !item.node.isWindow() && !A11yRole.isField(item.role)) {
                visible.put(item.node.key, item);
            }
        }
        for (Item item : mItems) {
            A11yNode node = item.node;
            Item source = visible.get(node.labeledBy);
            if (node.isSecret() || source == null || source == item
                    || source.node.key.window() != node.key.window()
                    || source.node.key.realWindow() != node.key.realWindow()) {
                continue;
            }
            item.labeledBy = source.id;
            if (item.label == null && A11yRole.isField(item.role)) {
                item.label = nonBlank(item, isBlank(source.node.description)
                        ? source.node.text : source.node.description);
            }
        }
    }

    private static boolean isTable(Item item) {
        return item.role.equals("grid") || item.role.equals("list");
    }

    /** Use only items left in this collection after pruning, masking and assigning IDs. */
    private static void resolveHeaders(Item table) {
        List<Item> cells = new ArrayList<>();
        collectCells(table, cells);
        List<Item> headers = new ArrayList<>();
        for (Item cell : cells) {
            cell.header = A11yRole.header(cell.node);
            if (cell.header != null) {
                headers.add(cell);
            }
        }
        if (headers.isEmpty()) {
            return;
        }
        for (Item cell : cells) {
            if (cell.header == null) {
                cell.rowHeader = headerFor(cell, headers, true);
                cell.columnHeader = headerFor(cell, headers, false);
            }
        }
    }

    private static void collectCells(Item parent, List<Item> cells) {
        for (Item child : parent.children) {
            A11yNode node = child.node;
            if (isTable(child) || node.collection || node.key.window() != parent.node.key.window()
                    || node.key.realWindow() != parent.node.key.realWindow()) {
                continue;
            }
            if ((node.item || A11yRole.header(node) != null) && !node.isSecret()
                    && !node.dataSensitive && !A11yRole.isField(child.role)) {
                cells.add(child);
            }
            collectCells(child, cells);
        }
    }

    /** Prefer an explicit label. Otherwise require one header covering the whole cell on its axis. */
    private static int headerFor(Item cell, List<Item> headers, boolean row) {
        int index = row ? cell.node.row : cell.node.column;
        int span = row ? cell.node.rowSpan : cell.node.columnSpan;
        int match = A11yNode.UNKNOWN;
        boolean ambiguous = false;
        for (Item header : headers) {
            if (!header.header.equals(row ? "row" : "column")) {
                continue;
            }
            if (header.id == cell.labeledBy) {
                return header.id;
            }
            int start = row ? header.node.row : header.node.column;
            int length = row ? header.node.rowSpan : header.node.columnSpan;
            if (start >= 0 && index >= start && span > 0
                    && (long) index + span <= (long) start + length) {
                ambiguous |= match != A11yNode.UNKNOWN;
                match = header.id;
            }
        }
        return ambiguous ? A11yNode.UNKNOWN : match;
    }

    /** Spend only the remaining text budget so older readers keep their labels and actions. */
    private void describeDetails() {
        for (Item item : mItems) {
            if (!item.node.isSecret()) {
                item.error = detail(item, item.node.error);
                if (item.node.compose) {
                    item.roleDescription = detail(item, item.node.roleDescription);
                }
            }
        }
    }

    private String detail(Item item, String value) {
        if (isBlank(value)) {
            return null;
        }
        Prefix part = fit(value, MAX_STRING_BYTES);
        String kept = part.text();
        int bytes = part.bytes();
        if (kept.length() < value.length() || mTextBytes + bytes > MAX_TEXT_BYTES) {
            mTruncated = item.truncated = true;
        }
        if (mTextBytes + bytes > MAX_TEXT_BYTES) {
            return null;
        }
        mTextBytes += bytes;
        return kept;
    }

    private void add(A11yNode node, List<Item> siblings, int depth) {
        node.password = mIds.isSecret(node);
        // Even a zero-area password field must not pass its children up to a live region.
        if (node.hidesChildren() || (!node.visible && node.isSecret())) {
            return;
        }
        String role = A11yRole.of(node);
        if (!node.visible || isWrapper(node, role)) {
            for (A11yNode child : node.children) {
                add(child, siblings, depth);
            }
            return;
        }
        if (mItems.size() == MAX_NODES || depth > MAX_DEPTH || mTextBytes >= MAX_TEXT_BYTES) {
            mTruncated = true;
            return;
        }
        Item item = new Item(node);
        item.role = role;
        node.offeredLinks = 0;
        mItems.add(item);
        siblings.add(item);
        describe(item);
        // A password field must not show its text through a virtual child.
        if (!node.isSecret()) {
            for (A11yNode child : node.children) {
                add(child, item.children, depth + 1);
            }
        }
        if (role.equals("list") && !item.children.isEmpty()
                && item.children.stream().allMatch(child -> child.role.equals("tab"))) {
            item.role = "tabs";
        }
        if (!node.hasBounds()) {
            enclose(item);
        }
    }

    /** True for a layout that says nothing about itself. Its children move up to its parent. */
    private static boolean isWrapper(A11yNode node, String role) {
        boolean plain = switch (role) {
            case "group", "unknown", "image", "text" -> true;
            default -> false;
        };
        return plain && !node.heading && isBlank(node.containerTitle)
                && !node.focusable && !node.checkable && !node.item && node.range == null
                && node.live == 0 && node.expanded == A11yNode.UNKNOWN
                && node.customActions.isEmpty()
                // Android offers this one on every view.
                && (node.actions.isEmpty() || node.actions.size() == 1
                        && node.actions.contains(A11yActions.A11Y_FOCUS))
                && isBlank(node.text) && isBlank(node.description) && isBlank(node.title)
                && isBlank(node.hint) && isBlank(node.state) && isBlank(node.tooltip)
                && isBlank(node.error);
    }

    private void describe(Item item) {
        A11yNode node = item.node;
        // Android puts the hint in the text of an empty field.
        String text = node.showingHint ? null : node.text;
        if (node.isSecret()) {
            // Any app-supplied string can contain part of the password, even an action label.
            if (text != null && !text.isEmpty()) {
                item.value = cutText(item, "\u2022".repeat(text.length()));
            }
        } else {
            describeNonSecret(item, text);
        }
        item.actions = A11yActions.names(node, item.role);
        item.left = node.left;
        item.top = node.top;
        item.right = node.right;
        item.bottom = node.bottom;

        if (A11yRole.isField(item.role) && node.selectionStart >= 0 && node.selectionEnd >= 0) {
            // Stay inside the value sent, which can be shorter than the field's text.
            int length = item.value == null ? 0 : item.value.length();
            int start = Math.min(length, Math.min(node.selectionStart, node.selectionEnd));
            int end = Math.min(length, Math.max(node.selectionStart, node.selectionEnd));
            item.selection = new int[] {start, end};
        }
    }

    private void describeNonSecret(Item item, String text) {
        A11yNode node = item.node;
        item.label = nonBlank(item, node.description);
        if (A11yRole.isText(item.role)) {
            item.value = text == null || text.isEmpty() ? null : cutText(item, text);
        } else if (item.label == null) {
            item.label = isBlank(text) ? null : cutText(item, text);
        }
        if (item.label == null) {
            item.label = nonBlank(item, node.title);
        }
        if (!node.isWindow()) {
            item.paneTitle = nonBlank(item, node.title);
        }
        item.containerTitle = nonBlank(item, node.containerTitle);
        item.hint = nonBlank(item, isBlank(node.hint) && node.showingHint ? node.text : node.hint);
        item.state = nonBlank(item, node.state);
        if (isBlank(node.error)) {
            item.help = nonBlank(item, node.tooltip);
        } else {
            item.help = cut(item, isBlank(node.tooltip) || node.error.equals(node.tooltip)
                    ? node.error : node.error + ". " + node.tooltip);
        }

        for (A11yNode.CustomAction action : node.customActions) {
            if (!addAction(item, action.id(), action.label())) {
                break;
            }
        }
        // App custom IDs start at 0x02000000. The snapshot budget keeps link IDs below that.
        for (A11yNode.InlineLink link : node.links) {
            String label = node.text.substring(link.start(), link.end());
            if (!addAction(item, node.offeredLinks + 1, label)) {
                break;
            }
            node.offeredLinks++;
        }
    }

    /** False once an action and some of its label no longer fit. */
    private boolean addAction(Item item, int id, String label) {
        if (MAX_TEXT_BYTES - mTextBytes > CUSTOM_ACTION_BYTES) {
            mTextBytes += CUSTOM_ACTION_BYTES;
            String kept = cut(item, label);
            if (kept != null) {
                item.customActions.add(new A11yNode.CustomAction(id, kept));
                return true;
            }
        }
        mTruncated = item.truncated = true;
        return false;
    }

    /** The text that an edit would replace. Remembers whether the Mac has seen all of it. */
    private String cutText(Item item, String text) {
        String kept = cut(item, text);
        item.node.partial = kept == null || kept.length() < text.length();
        return kept;
    }

    private String nonBlank(Item item, String value) {
        return isBlank(value) ? null : cut(item, value);
    }

    /** Spends no more than what is left for the whole snapshot. Null if not one character fits. */
    private String cut(Item item, String value) {
        Prefix part = fit(value, Math.min(MAX_STRING_BYTES, MAX_TEXT_BYTES - mTextBytes));
        String kept = part.text();
        if (kept.length() < value.length()) {
            item.truncated = true;
            mTruncated = true;
        }
        mTextBytes += part.bytes();
        return kept.isEmpty() ? null : kept;
    }

    /** Shortens a string to this much UTF-8 without splitting a character. */
    static String prefix(String value, int limit) {
        return fit(value, limit).text();
    }

    private record Prefix(String text, int bytes) {}

    private static Prefix fit(String value, int limit) {
        boolean malformed = false;
        int bytes = 0;
        int end = 0;
        while (end < value.length()) {
            char c = value.charAt(end);
            int size = c < 0x80 ? 1 : c < 0x800 ? 2 : 3;
            if (Character.isSurrogate(c)) {
                if (end + 1 < value.length() && Character.isSurrogatePair(c, value.charAt(end + 1))) {
                    size = 4;
                } else {
                    malformed = true;
                }
            }
            if (bytes + size > limit) {
                break;
            }
            bytes += size;
            end += size == 4 ? 2 : 1;
        }
        String text = value.substring(0, end);
        // An unpaired surrogate uses the encoder's replacement bytes.
        return new Prefix(text, malformed ? text.getBytes(StandardCharsets.UTF_8).length : bytes);
    }

    /** Some containers report no area. Use the area of what they contain. */
    private static void enclose(Item item) {
        boolean first = true;
        for (Item child : item.children) {
            if (child.right <= child.left || child.bottom <= child.top) {
                continue;
            }
            item.left = first ? child.left : Math.min(item.left, child.left);
            item.top = first ? child.top : Math.min(item.top, child.top);
            item.right = first ? child.right : Math.max(item.right, child.right);
            item.bottom = first ? child.bottom : Math.max(item.bottom, child.bottom);
            first = false;
        }
    }

    /**
     * Each window remembers a focused view, so only the focused window counts. A WebView and the
     * element inside it both report focus. The inner one comes later.
     */
    private static Integer focus(List<Item> roots) {
        Integer focus = null;
        for (Item root : roots) {
            if (root.node.focused) {
                for (Item child : root.children) {
                    Integer found = innerFocus(child);
                    focus = found != null ? found : focus;
                }
            }
        }
        return focus;
    }

    private static Integer innerFocus(Item item) {
        Integer focus = item.node.focused ? item.id : null;
        for (Item child : item.children) {
            Integer found = innerFocus(child);
            if (found != null) {
                focus = found;
            }
        }
        return focus;
    }

    static boolean isBlank(String value) {
        return value == null || value.isBlank();
    }
}
