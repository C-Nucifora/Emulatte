package org.local.emulatte.guest;

import android.content.res.Resources;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.Parcel;
import android.os.SystemClock;
import android.text.Spanned;
import android.text.style.AccessibilityClickableSpan;
import android.text.style.AccessibilityURLSpan;
import android.text.style.ClickableSpan;
import android.text.style.URLSpan;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.accessibility.AccessibilityWindowInfo;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.function.BooleanSupplier;
import java.util.function.Supplier;
import java.util.function.ToIntFunction;

/** Copies the windows and views of one display into {@link A11yNode} objects. */
final class A11yReader {
    /**
     * Most views read for one snapshot. Wrappers count here but are not sent. It bounds the calls
     * into an app that never runs out of virtual views.
     */
    private static final int MAX_READ = A11yTree.MAX_NODES;
    /** The later steps recurse to this depth. */
    private static final int MAX_READ_DEPTH = 100;

    /** How long Android waits for an app to answer one call. Then the call returns null. */
    private static final long CALL_TIMEOUT_MS = 5_000;

    /** Fetches children ahead of time. Without it each view is a separate call to the app. */
    private static final int PREFETCH = AccessibilityNodeInfo.FLAG_PREFETCH_DESCENDANTS_HYBRID;

    /** Android's action IDs and their protocol names. */
    static final Map<Integer, String> ACTIONS = Map.ofEntries(
            Map.entry(AccessibilityAction.ACTION_CLICK.getId(), "click"),
            Map.entry(AccessibilityAction.ACTION_LONG_CLICK.getId(), "longClick"),
            Map.entry(AccessibilityAction.ACTION_FOCUS.getId(), "focus"),
            Map.entry(AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS.getId(),
                    A11yActions.A11Y_FOCUS),
            Map.entry(AccessibilityAction.ACTION_SCROLL_FORWARD.getId(),
                    A11yActions.SCROLL_FORWARD),
            Map.entry(AccessibilityAction.ACTION_SCROLL_BACKWARD.getId(),
                    A11yActions.SCROLL_BACKWARD),
            Map.entry(AccessibilityAction.ACTION_SCROLL_UP.getId(), "scrollUp"),
            Map.entry(AccessibilityAction.ACTION_SCROLL_DOWN.getId(), "scrollDown"),
            Map.entry(AccessibilityAction.ACTION_SCROLL_LEFT.getId(), "scrollLeft"),
            Map.entry(AccessibilityAction.ACTION_SCROLL_RIGHT.getId(), "scrollRight"),
            Map.entry(AccessibilityAction.ACTION_SET_TEXT.getId(), "setText"),
            Map.entry(AccessibilityAction.ACTION_SET_SELECTION.getId(), "setSelection"),
            Map.entry(AccessibilityAction.ACTION_EXPAND.getId(), "expand"),
            Map.entry(AccessibilityAction.ACTION_COLLAPSE.getId(), "collapse"),
            Map.entry(AccessibilityAction.ACTION_DISMISS.getId(), "dismiss"),
            Map.entry(AccessibilityAction.ACTION_SET_PROGRESS.getId(), A11yActions.SET_PROGRESS));

    private final A11yBridge mBridge;
    private final A11yIds mIds;
    private final A11yBudget.Read mRoom;
    private final BooleanSupplier mCancelled;
    private boolean mFull;
    private boolean mStopped;
    private final Set<A11yNode.Key> mSeen = new HashSet<>();
    private int mFocusedWindow = A11yNode.UNKNOWN;
    private boolean mConflict;
    private A11yNode.Mark mIncompleteHost;
    private final List<A11yNode.Mark> mParents = new ArrayList<>();
    private Editor mEditor;
    private int mViewsRead;
    private boolean mCut;
    /** The app of the window being read let a call time out. */
    private boolean mHung;
    private boolean mAnyHung;
    /** A sibling hint would have cached a row without its descendants in this window. */
    private boolean mUnexpectedRow;

    A11yReader(A11yBridge bridge) {
        this(bridge, bridge.ids, null, () -> false);
    }

    A11yReader(A11yBridge bridge, A11yIds ids, A11yBudget.Read room, BooleanSupplier cancelled) {
        mBridge = bridge;
        mIds = ids;
        mRoom = room;
        mCancelled = cancelled;
    }

    A11yTree.Snapshot read(int display, A11yRead read) {
        return read(display, read, item -> mIds.of(item.node.key));
    }

    A11yTree.Snapshot read(int display, A11yRead read, ToIntFunction<A11yTree.Item> number) {
        List<A11yNode> windows = new ArrayList<>();
        // Android lists windows front to back.
        List<AccessibilityWindowInfo> infos = mBridge.getWindowsOnAllDisplays().get(display);
        for (AccessibilityWindowInfo info : infos == null
                ? List.<AccessibilityWindowInfo>of() : infos) {
            if (isKeyboard(info)) {
                continue;
            }
            if (mFull || mViewsRead == MAX_READ || stopped()) {
                mCut = true;
                break;
            }
            CharSequence title = info.getTitle();
            if (mRoom != null && !mRoom.view(title == null ? 0 : 2 * title.length())) {
                mFull = mCut = true;
                break;
            }
            A11yNode window = new A11yNode(
                    new A11yNode.Key(info.getId(), A11yNode.WINDOW), null);
            window.title = string(title);
            window.focused = info.isFocused();
            if (window.focused && info.getDisplayId() != display) {
                // A moving window may disagree with the display list.
                read.discardInput();
            }
            Rect bounds = new Rect();
            info.getBoundsInScreen(bounds);
            place(window, bounds);
            windows.add(window);
            readViews(window, info);
        }
        // Hints only refine the order. Leave them out if an app has stopped answering.
        mHung = mAnyHung;
        for (A11yNode window : windows) {
            hint(window);
        }
        A11yTree.Snapshot tree = stopped() ? null : read.build(windows, mIds, mCut, number);
        if (tree != null && read.input() != null) {
            // Masking is known now. Inspect the original views, including those
            // that did not fit in the outgoing tree.
            for (A11yNode window : windows) {
                if (!window.focused) {
                    continue;
                }
                if (mFocusedWindow != A11yNode.UNKNOWN) {
                    mConflict = true;
                    break;
                }
                mFocusedWindow = window.key.window();
                for (A11yNode child : window.children) {
                    findFocus(child, null, tree.truncated());
                }
            }
        }
        return tree;
    }

    /** No text, node handles or Mac IDs. A field can be read without ever getting an ID. */
    record Editor(A11yNode.Key key, A11yNode.Mark mark, int connection, String role,
            A11yNode.Mark web) {}

    Editor editor() {
        return mConflict ? null : mEditor;
    }

    /** A field can keep its identity even when its parents change. Save only their IDs. */
    record Observation(Object input, Editor editor, List<A11yNode.Mark> parents) {}

    Observation observation(Object input) {
        Editor field = editor();
        return field == null ? null : new Observation(input, field, List.copyOf(mParents));
    }

    /** A partial walk can miss an editor inside a focused virtual view host. */
    boolean lostFocus(Observation previous) {
        if (mConflict || previous == null) {
            return mConflict;
        }
        A11yNode.Key key = previous.editor().key();
        return (mFocusedWindow != A11yNode.UNKNOWN && mFocusedWindow != key.window())
                || (mIncompleteHost != null && !previous.parents().contains(mIncompleteHost))
                || (mEditor == null && mSeen.contains(key));
    }

    // Only innermost focus counts. A WebView and its editor can both report
    // focus, but two focused siblings disagree even if only one fits on the wire.
    private boolean findFocus(A11yNode node, A11yNode.Mark web, boolean cut) {
        if (node.hidesChildren() || (!node.focused && node.children.isEmpty())) {
            return false;
        }
        // A cut can leave descendants unvisited by A11yTree's masking pass.
        if (node.isSecret() || (cut && mIds.isSecret(node))) {
            // A virtual child can have focus even when its password
            // container does not. Keep only that fact.
            boolean focused = containsFocus(node);
            mConflict |= focused;
            return focused;
        }
        String role = A11yRole.of(node);
        boolean isWeb = "web".equals(role);
        // Nested frames belong to the same outer web page.
        if (isWeb && web == null) {
            web = node.mark;
        }
        boolean inner = false;
        for (A11yNode child : node.children) {
            inner |= findFocus(child, web, cut);
        }
        if (inner) {
            // Only the path back from the unique focused field, up to MAX_READ_DEPTH.
            if (!mConflict && mEditor != null) {
                mParents.add(node.mark);
            }
            return true;
        }
        if (!node.focused || !node.visible) {
            return false;
        }
        if (mEditor != null || mIncompleteHost != null || !node.enabled || node.dataSensitive) {
            mConflict = true;
        } else if (!node.editable && cut && node.missingChildren) {
            mIncompleteHost = node.mark;
        } else if (node.editable && A11yRole.isField(role)
                && node.handle instanceof AccessibilityNodeInfo info) {
            int connection = info.getConnectionId();
            if (connection < 0) {
                mConflict = true;
            } else {
                mEditor = new Editor(node.key, node.mark, connection, role, web);
            }
        } else {
            mConflict = true;
        }
        return true;
    }

    private static boolean containsFocus(A11yNode node) {
        if (node.focused && node.visible) {
            return true;
        }
        for (A11yNode child : node.children) {
            if (containsFocus(child)) {
                return true;
            }
        }
        return false;
    }

    /**
     * An on-screen keyboard shows what is typed, passwords too, in key previews and suggestions.
     * Android gives its popups an ordinary type, so their parents count.
     */
    private static boolean isKeyboard(AccessibilityWindowInfo info) {
        for (AccessibilityWindowInfo at = info; at != null; at = at.getParent()) {
            if (at.getType() == AccessibilityWindowInfo.TYPE_INPUT_METHOD) {
                return true;
            }
        }
        return false;
    }

    /** True if an app stopped answering, so the snapshot lacks some of its views. */
    boolean anyHung() {
        return mAnyHung;
    }

    /**
     * Asks an app for a view. After one call has timed out this returns null at once. Otherwise
     * an app that hangs could hold the watch for 5 seconds for each of its views.
     */
    private AccessibilityNodeInfo ask(Supplier<AccessibilityNodeInfo> call) {
        if (mHung || mFull || stopped()) {
            return null;
        }
        long start = SystemClock.uptimeMillis();
        AccessibilityNodeInfo info = call.get();
        if (info == null && SystemClock.uptimeMillis() - start >= CALL_TIMEOUT_MS) {
            mHung = true;
            mAnyHung = true;
            mCut = true;
        }
        if (info != null && mRoom != null) {
            // Measure what Android actually sent, including extras, children and span data.
            Parcel parcel = Parcel.obtain();
            try {
                info.writeToParcel(parcel, 0);
                if (!mRoom.view(parcel.dataSize())) {
                    mFull = mCut = true;
                    return null;
                }
            } finally {
                parcel.recycle();
            }
        }
        return info;
    }

    private boolean stopped() {
        mStopped = mStopped || mCancelled.getAsBoolean();
        return mStopped;
    }

    boolean full() {
        return mFull;
    }

    private void readViews(A11yNode window, AccessibilityWindowInfo windowInfo) {
        mHung = false;
        mUnexpectedRow = false;
        mViewsRead++;
        AccessibilityNodeInfo root = ask(() -> windowInfo.getRoot(PREFETCH));
        if (root == null) {
            mCut |= window.focused;
            return;
        }
        if (!window.key.accepts(key(root, root.getWindowId()), false, false, 0)) {
            mCut = true;
            return;
        }
        // Reconnecting to accessibility gives the same window new registration IDs.
        // Keep those for actions and labels, but use the task and root view for masking.
        int rootView = AccessibilityNodeInfo.getAccessibilityViewId(root.getSourceNodeId());
        long host = ((long) windowInfo.getTaskId() << 32) | Integer.toUnsignedLong(rootView);
        visit(window, root, host, 1, 0);
    }

    /** Ask for one child at a time. Return the number of ordinary leaves at the end. */
    private int visit(A11yNode parent, AccessibilityNodeInfo info, long host, int depth,
            int previousLeaves) {
        A11yNode.Key key = key(info, parent.key.window());
        if (!mSeen.add(key)) {
            return 0;
        }
        long leash = parent.isWindow() ? A11yNode.WINDOW
                : parent.key.realWindow() == key.realWindow() ? parent.mark.field().leash() : parent.key.view();
        A11yNode.Mark mark = new A11yNode.Mark(host,
                new A11yNode.Field(leash, key.view()), key.window());
        A11yNode node = copy(info, new A11yNode(key, info, mark));
        parent.children.add(node);
        if (node.hidesChildren()) {
            return 0;
        }
        int count = info.getChildCount();
        // Android skips descendant prefetch for cached siblings. Predict a row of
        // leaves from the ends of the last two groups, then check two leaves here.
        boolean trySiblings = depth > 1 && count >= 4
                && count <= AccessibilityNodeInfo.MAX_NUMBER_OF_PREFETCHED_NODES
                && node.key.window() == node.key.realWindow() && !node.isSecret() && !node.dataSensitive;
        int leaves = 0;
        int lastLeaves = 0;
        int priorLeaves = 0;
        boolean hinted = false;
        for (int i = 0; i < count; i++) {
            if (mHung || mFull || stopped()
                    || mViewsRead == MAX_READ || depth == MAX_READ_DEPTH) {
                mCut = true;
                break;
            }
            // A missing, duplicate or rejected child still costs a call.
            mViewsRead++;
            // On a cache miss Android rebuilds the parent and all earlier siblings.
            // Send a delayed hint only if it can save at least that many calls.
            int remaining = count - i - 1;
            boolean siblings = trySiblings && !hinted && !mUnexpectedRow
                    && leaves >= 2 && !mCut && remaining > 0
                    && count - i + 2 <= previousLeaves
                    && (leaves == 2 || remaining >= i + 1)
                    && remaining <= MAX_READ - mViewsRead
                    && info.getChildId(i) != AccessibilityNodeInfo.LEASHED_NODE_ID;
            hinted |= siblings;
            int flags = siblings ? PREFETCH | AccessibilityNodeInfo.FLAG_PREFETCH_SIBLINGS : PREFETCH;
            int index = i;
            AccessibilityNodeInfo child = ask(() -> info.getChild(index, flags));
            if (child == null) {
                // An immediate null also leaves this read incomplete. Only
                // a timeout warrants skipping the rest of the app's views.
                mCut = true;
                continue;
            }
            boolean leashed = info.getChildId(i) == AccessibilityNodeInfo.LEASHED_NODE_ID;
            if (accepts(node, info, child, leashed)) {
                boolean leaf = child.getChildCount() == 0;
                if (hinted && !leaf) {
                    mUnexpectedRow = true;
                }
                int tail = visit(node, child, host, depth + 1, Math.min(lastLeaves, priorLeaves));
                priorLeaves = lastLeaves;
                lastLeaves = tail;
                if (trySiblings) {
                    trySiblings = !leashed && !mCut && node.children.size() == i + 1
                            && !node.children.get(i).isSecret() && !node.children.get(i).dataSensitive;
                    leaves = leaf ? leaves + 1 : 0;
                }
            } else {
                mCut = true;
            }
        }
        node.missingChildren |= node.children.size() != count;
        parent.missingChildren |= node.missingChildren;
        return trySiblings && !mCut ? leaves : 0;
    }

    private static boolean accepts(A11yNode parent, AccessibilityNodeInfo info,
            AccessibilityNodeInfo child, boolean leashed) {
        int outer = parent.key.window();
        if (!parent.key.accepts(key(child, outer), leashed, child.getLeashedParent() != null,
                child.getLeashedParentNodeId())) {
            return false;
        }
        int host = child.getWindowId();
        if (!leashed) {
            return host == info.getWindowId();
        }
        // A nested SurfaceView supplies its immediate host, or no host if accessibility
        // started later. Android resolves the leash chain to the outer window by token.
        if (host == outer) {
            return true;
        }
        if (host != parent.key.realWindow() && host != child.getRealWindowId()) {
            return false;
        }
        AccessibilityWindowInfo window = child.getWindow();
        return window != null && window.getId() == outer;
    }

    /** Reads traversal hints and labels last. By then the views they name are in Android's cache. */
    @SuppressWarnings("deprecation") // getLabeledBy resolves a single view through ask's timeout.
    private void hint(A11yNode node) {
        if (node.handle instanceof AccessibilityNodeInfo info) {
            AccessibilityNodeInfo before = ask(info::getTraversalBefore);
            AccessibilityNodeInfo after = ask(info::getTraversalAfter);
            node.before = related(node, before);
            node.after = related(node, after);
            if (!node.isSecret()) {
                AccessibilityNodeInfo label = ask(info::getLabeledBy);
                node.labeledBy = related(node, label);
            }
        }
        for (A11yNode child : node.children) {
            hint(child);
        }
    }

    private static A11yNode.Key related(A11yNode node, AccessibilityNodeInfo other) {
        AccessibilityNodeInfo info = (AccessibilityNodeInfo) node.handle;
        return other != null && other.getWindowId() == info.getWindowId()
                && other.getRealWindowId() == node.key.realWindow()
                ? key(other, node.key.window()) : null;
    }

    static A11yNode.Key key(AccessibilityNodeInfo info, int outer) {
        // Keep the verified host in the key even when a leashed view has its own window ID.
        return new A11yNode.Key(outer, info.getRealWindowId(), info.getSourceNodeId());
    }

    static A11yNode copy(AccessibilityNodeInfo info) {
        return copy(info, new A11yNode(key(info, info.getWindowId()), info));
    }

    static String webRole(AccessibilityNodeInfo info) {
        return plain(info.getExtras().getCharSequence("AccessibilityNodeInfo.chromeRole"));
    }

    private static A11yNode copy(AccessibilityNodeInfo info, A11yNode node) {
        node.className = plain(info.getClassName());
        node.webRole = webRole(info);
        node.roleDescription = plain(
                info.getExtras().getCharSequence("AccessibilityNodeInfo.roleDescription"));

        node.compose = info.getAvailableExtraData().contains("androidx.compose.ui.semantics.id");
        CharSequence text = info.getText();
        node.text = string(text);
        if (text instanceof Spanned spanned) {
            for (ClickableSpan span : spanned.getSpans(0, text.length(), ClickableSpan.class)) {
                // Android uses the original span ID to find the link in the app at click time.
                AccessibilityClickableSpan original = originalSpan(span);
                node.addLink(spanned.getSpanStart(span), spanned.getSpanEnd(span),
                        original == null ? -1 : original.getOriginalClickableSpanId(),
                        span instanceof AccessibilityURLSpan url ? url.getURL() : null,
                        () -> original != null && clickSpan(info, original));
            }
        }
        node.error = string(info.getError());
        node.description = string(info.getContentDescription());
        node.title = string(info.getPaneTitle());
        node.containerTitle = string(info.getContainerTitle());
        node.hint = string(info.getHintText());
        node.state = string(info.getStateDescription());
        node.tooltip = string(info.getTooltipText());

        node.visible = info.isVisibleToUser();
        node.enabled = info.isEnabled();
        node.focusable = info.isFocusable() || info.isScreenReaderFocusable();
        node.focused = info.isFocused();
        node.selected = info.isSelected();
        node.editable = info.isEditable();
        node.multiLine = info.isMultiLine();
        node.password = info.isPassword();
        node.inputType = info.getInputType();
        node.showingHint = info.isShowingHintText();
        node.heading = info.isHeading();
        node.dataSensitive = info.isAccessibilityDataSensitive();
        node.scrollable = info.isScrollable();
        node.clickable = info.isClickable();
        node.checkable = info.isCheckable();
        node.checked = info.getChecked();
        node.live = info.getLiveRegion();
        node.selectionStart = info.getTextSelectionStart();
        node.selectionEnd = info.getTextSelectionEnd();

        for (AccessibilityAction action : info.getActionList()) {
            String name = ACTIONS.get(action.getId());
            if (name != null) {
                node.actions.add(name);
            } else if (A11yActions.isCustom(action.getId(), action.getLabel())) {
                node.customActions.add(new A11yNode.CustomAction(
                        action.getId(), action.getLabel().toString()));
            }
        }
        node.expanded = switch (info.getExpandedState()) {
            case AccessibilityNodeInfo.EXPANDED_STATE_COLLAPSED -> 0;
            case AccessibilityNodeInfo.EXPANDED_STATE_PARTIAL,
                    AccessibilityNodeInfo.EXPANDED_STATE_FULL -> 1;
            // Older apps show their state through the action that they offer.
            default -> node.actions.contains("expand") ? 0
                    : node.actions.contains("collapse") ? 1 : A11yNode.UNKNOWN;
        };

        AccessibilityNodeInfo.RangeInfo range = info.getRangeInfo();
        if (range != null
                && range.getType() != AccessibilityNodeInfo.RangeInfo.RANGE_TYPE_INDETERMINATE) {
            node.range = new A11yNode.Range(range.getMin(), range.getMax(), range.getCurrent());
        }
        AccessibilityNodeInfo.CollectionInfo collection = info.getCollectionInfo();
        if (collection != null) {
            node.collection = true;
            node.rows = collection.getRowCount();
            node.columns = collection.getColumnCount();
        }
        AccessibilityNodeInfo.CollectionItemInfo item = info.getCollectionItemInfo();
        if (item != null) {
            node.item = true;
            node.row = item.getRowIndex();
            node.column = item.getColumnIndex();
            node.rowSpan = item.getRowSpan();
            node.columnSpan = item.getColumnSpan();
        }
        Rect bounds = new Rect();
        info.getBoundsInScreen(bounds);
        place(node, bounds);
        return node;
    }

    private static void place(A11yNode node, Rect bounds) {
        node.left = bounds.left;
        node.top = bounds.top;
        node.right = bounds.right;
        node.bottom = bounds.bottom;
    }

    /** Wrappers get new IDs when parceled. Android looks up the original span ID. */
    private static AccessibilityClickableSpan originalSpan(ClickableSpan span) {
        if (span instanceof AccessibilityClickableSpan clickable) {
            return clickable;
        }
        if (span instanceof AccessibilityURLSpan url) {
            // Android 17 parcels the URL first, then the private clickable span.
            Parcel parcel = Parcel.obtain();
            try {
                url.writeToParcel(parcel, 0);
                parcel.setDataPosition(0);
                new URLSpan(parcel);
                return new AccessibilityClickableSpan(parcel);
            } finally {
                parcel.recycle();
            }
        }
        return null;
    }

    /** Span.onClick drops Android's result. Ask through the refreshed node. */
    private static boolean clickSpan(AccessibilityNodeInfo info, AccessibilityClickableSpan target) {
        int action = Resources.getSystem().getIdentifier(
                "accessibilityActionClickOnClickableSpan", "id", "android");
        if (action == 0) {
            return false;
        }
        Bundle args = new Bundle();
        args.putParcelable(AccessibilityNodeInfo.ACTION_ARGUMENT_ACCESSIBLE_CLICKABLE_SPAN, target);
        return info.performAction(action, args);
    }

    private static String string(CharSequence value) {
        return value == null ? null : value.toString();
    }

    private static String plain(CharSequence value) {
        return value == null ? "" : value.toString();
    }
}
