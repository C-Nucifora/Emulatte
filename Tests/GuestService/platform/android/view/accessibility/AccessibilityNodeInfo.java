package android.view.accessibility;

import android.os.Bundle;

import java.util.ArrayList;
import java.util.List;

/** A view can change identity, text or input focus during an Android call. */
public class AccessibilityNodeInfo {
    public static final int FLAG_PREFETCH_SIBLINGS = 1 << 1;
    public static final int FLAG_PREFETCH_DESCENDANTS_HYBRID = 1 << 2;
    public static final int MAX_NUMBER_OF_PREFETCHED_NODES = 50;
    public static final int EXPANDED_STATE_COLLAPSED = 1, EXPANDED_STATE_PARTIAL = 2,
            EXPANDED_STATE_FULL = 3;
    public static final long LEASHED_NODE_ID = -2;
    public static final String ACTION_ARGUMENT_ACCESSIBLE_CLICKABLE_SPAN = "link",
            ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE = "text",
            ACTION_ARGUMENT_SELECTION_START_INT = "start", ACTION_ARGUMENT_SELECTION_END_INT = "end",
            ACTION_ARGUMENT_PROGRESS_VALUE = "value";
    public record AccessibilityAction(int getId) {
        public String getLabel() { return null; }
        public static final AccessibilityAction ACTION_CLICK = new AccessibilityAction(1);
        public static final AccessibilityAction ACTION_LONG_CLICK = new AccessibilityAction(2);
        public static final AccessibilityAction ACTION_FOCUS = new AccessibilityAction(3);
        public static final AccessibilityAction ACTION_ACCESSIBILITY_FOCUS = new AccessibilityAction(4);
        public static final AccessibilityAction ACTION_SCROLL_FORWARD = new AccessibilityAction(5);
        public static final AccessibilityAction ACTION_SCROLL_BACKWARD = new AccessibilityAction(6);
        public static final AccessibilityAction ACTION_SCROLL_UP = new AccessibilityAction(7);
        public static final AccessibilityAction ACTION_SCROLL_DOWN = new AccessibilityAction(8);
        public static final AccessibilityAction ACTION_SCROLL_LEFT = new AccessibilityAction(9);
        public static final AccessibilityAction ACTION_SCROLL_RIGHT = new AccessibilityAction(10);
        public static final AccessibilityAction ACTION_SET_TEXT = new AccessibilityAction(11);
        public static final AccessibilityAction ACTION_SET_SELECTION = new AccessibilityAction(12);
        public static final AccessibilityAction ACTION_EXPAND = new AccessibilityAction(13);
        public static final AccessibilityAction ACTION_COLLAPSE = new AccessibilityAction(14);
        public static final AccessibilityAction ACTION_DISMISS = new AccessibilityAction(15);
        public static final AccessibilityAction ACTION_SET_PROGRESS = new AccessibilityAction(16);
        public static final AccessibilityAction ACTION_SHOW_ON_SCREEN = new AccessibilityAction(17);
    }
    public static final int ACTION_FOCUS = AccessibilityAction.ACTION_FOCUS.getId();
    public static final int ACTION_ACCESSIBILITY_FOCUS = AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS.getId();
    public static final int ACTION_SET_TEXT = AccessibilityAction.ACTION_SET_TEXT.getId();
    public static final int ACTION_SET_SELECTION = AccessibilityAction.ACTION_SET_SELECTION.getId();

    public record RangeInfo(float getMin, float getMax, float getCurrent, int getType) {
        public static final int RANGE_TYPE_INDETERMINATE = 0, RANGE_TYPE_INT = 1;
    }
    public record CollectionInfo(int getRowCount, int getColumnCount) {}
    public record CollectionItemInfo(int getRowIndex, int getColumnIndex, int getRowSpan,
            int getColumnSpan) {}

    public int host, window;
    public int outer = -1;
    public long id, parent;
    public String text;
    public boolean focused, editable, password;
    public int live;
    public Runnable onRead = () -> {};
    public Runnable onRefresh = () -> {};
    public AccessibilityNodeInfo refreshed;
    public final List<AccessibilityNodeInfo> children = new ArrayList<>();
    public static int performed;

    public AccessibilityNodeInfo(int window, long id, String text) {
        this.host = this.window = window;
        this.id = id;
        this.text = text;
    }

    private record Address(int connection, int window, long id) {}
    private static final java.util.Map<Address, AccessibilityNodeInfo> connections =
            new java.util.concurrent.ConcurrentHashMap<>();
    public int connectionId = 1;
    private int connection;
    private boolean sealed;

    public AccessibilityNodeInfo() {}
    public void writeToParcel(android.os.Parcel parcel, int flags) {
        parcel.size = 256 + (text == null ? 0 : text.length() * 2) + children.size() * 8;
    }
    public int getConnectionId() {
        connections.put(new Address(connectionId, window, id), this);
        return connectionId;
    }
    public void setConnectionId(int id) { connection = id; }
    public void setSourceNodeId(long source, int real) { id = source; window = real; }
    public void setSealed(boolean value) { sealed = value; }

    public AccessibilityNodeInfo(AccessibilityNodeInfo source) {
        this(source.window, source.id, source.text);
        host = source.host;
        outer = source.outer;
        refreshed = source.refreshed;
    }

    public boolean refresh() {
        AccessibilityNodeInfo source = connections.get(new Address(connection, window, id));
        if (!sealed || source == null || source.id != id || source.window != window) return false;
        source.onRefresh.run();
        refreshed = source.refreshed == null ? source : source.refreshed;
        host = refreshed.host;
        outer = refreshed.outer;
        window = refreshed.window;
        id = refreshed.id;
        text = refreshed.text;
        focused = refreshed.isFocused();
        editable = refreshed.isEditable();
        password = refreshed.isPassword();
        return true;
    }

    public boolean performAction(int action) { return performAction(action, null); }
    public boolean performAction(int action, Bundle args) {
        if (sealed) return refreshed.performAction(action, args);
        performed++;
        return true;
    }
    public AccessibilityWindowInfo getWindow() {
        return new AccessibilityWindowInfo(outer == -1 ? host : outer, 7, this);
    }
    public int getWindowId() { return host; }
    public int getRealWindowId() { return window; }
    public static int getAccessibilityViewId(long source) { return (int) source; }
    public long getSourceNodeId() { return id; }
    public int getChildCount() { return children.size(); }
    public AccessibilityNodeInfo getChild(int i, int flags) { return children.get(i); }
    public long getChildId(int i) {
        // Android can still have an ID after the child is gone.
        AccessibilityNodeInfo child = children.get(i);
        if (child == null) return Long.MIN_VALUE + i;
        return child.parent == 0 ? child.id : LEASHED_NODE_ID;
    }
    public Object getLeashedParent() { return parent == 0 ? null : this; }
    public long getLeashedParentNodeId() { return parent; }
    public void getBoundsInScreen(android.graphics.Rect rect) {}
    public Bundle getExtras() { return sealed ? refreshed.getExtras() : new Bundle(); }
    public List<String> getAvailableExtraData() { return List.of(); }
    public List<AccessibilityAction> getActionList() { return List.of(AccessibilityAction.ACTION_SET_TEXT, AccessibilityAction.ACTION_CLICK); }
    public CharSequence getText() { onRead.run(); return sealed ? refreshed.getText() : text; }
    public boolean isFocused() { return focused; }
    public boolean isPassword() { return password; }
    public boolean isEditable() { return editable; }
    public int getLiveRegion() { return live; }
    public RangeInfo getRangeInfo() { return null; }
    public CollectionInfo getCollectionInfo() { return null; }
    public CollectionItemInfo getCollectionItemInfo() { return null; }
    public AccessibilityNodeInfo getTraversalBefore() { return null; }
    public AccessibilityNodeInfo getTraversalAfter() { return null; }
    public AccessibilityNodeInfo getLabeledBy() { return null; }
    public String getClassName() { return null; }
    public String getError() { return null; }
    public String getContentDescription() { return sealed ? refreshed.getContentDescription() : null; }
    public String getPaneTitle() { return null; }
    public String getContainerTitle() { return null; }
    public String getHintText() { return null; }
    public String getStateDescription() { return null; }
    public String getTooltipText() { return null; }
    public boolean isVisibleToUser() { return !sealed || refreshed.isVisibleToUser(); }
    public boolean isEnabled() { return !sealed || refreshed.isEnabled(); }
    public boolean isFocusable() { return false; }
    public boolean isScreenReaderFocusable() { return false; }
    public boolean isSelected() { return false; }
    public boolean isMultiLine() { return false; }
    public boolean isShowingHintText() { return false; }
    public boolean isAccessibilityDataSensitive() { return sealed && refreshed.isAccessibilityDataSensitive(); }
    public boolean isHeading() { return false; }
    public boolean isScrollable() { return false; }
    public boolean isClickable() { return false; }
    public boolean isCheckable() { return false; }
    public int getInputType() { return sealed ? refreshed.getInputType() : 0; }
    public int getChecked() { return 0; }
    public int getExpandedState() { return 0; }
    public int getTextSelectionStart() { return -1; }
    public int getTextSelectionEnd() { return -1; }
}
