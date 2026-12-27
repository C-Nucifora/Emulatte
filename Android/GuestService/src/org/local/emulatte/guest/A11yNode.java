package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;
import java.util.function.BooleanSupplier;

/** One window or view as Android reported it, before pruning. Has no Android types. */
final class A11yNode {
    /** The {@code view} part of a window's key. No view has this ID. */
    static final long WINDOW = Long.MIN_VALUE;

    static final int UNKNOWN = -1;

    /** Android's own identity for a view, or for a virtual view inside one. */
    record Key(int window, int realWindow, long view) {
        Key(int window, long view) {
            this(window, window, view);
        }

        /** Only a reciprocal leash can cross from a host view into an embedded hierarchy. */
        boolean accepts(Key child, boolean leashed, boolean hasParent, long parentView) {
            if (child.window != window || child.realWindow < 0 || child.view == WINDOW) {
                return false;
            }
            if (leashed) {
                return view != WINDOW && hasParent && parentView == view
                        && child.realWindow != realWindow && child.realWindow != window;
            }
            return child.realWindow == realWindow;
        }
    }

    /** A window registration can change without the views changing. */
    record Field(long leash, long view) {}

    record Mark(long host, Field field, int window) {
        Mark(long host, long leash, long view) {
            this(host, new Field(leash, view), (int) host);
        }
    }

    record Range(float min, float max, float current) {}

    record CustomAction(int id, String label) {}

    record InlineLink(int start, int end, int spanId, String url, BooleanSupplier click) {}

    final Key key;
    final Mark mark;
    /** Whatever the reader needs to act on this node later. Never inspected or sent. */
    final Object handle;
    final List<A11yNode> children = new ArrayList<>();

    String className = "";
    /** Chromium's role name on WebView nodes, for example {@code rootWebArea}. */
    String webRole = "";
    String roleDescription = "";
    boolean compose;

    String text;
    String description;
    /** A window title or a pane title. */
    String title;
    String containerTitle;
    String hint;
    String state;
    String tooltip;
    String error;
    Key labeledBy;

    boolean visible = true;
    boolean enabled = true;
    boolean focusable;
    boolean focused;
    /** Android left part of this subtree unread, before any text or frame limits. */
    boolean missingChildren;
    boolean selected;
    boolean editable;
    boolean multiLine;
    boolean password;
    boolean editorMasked;
    boolean showingHint;
    boolean link;
    boolean heading;
    boolean scrollable;
    boolean clickable;
    boolean checkable;
    /** 0, 1 or 2 for mixed. Means nothing unless {@link #checkable} is set. */
    int checked;
    /** 0, 1 or {@link #UNKNOWN}. */
    int expanded = UNKNOWN;
    /** 0 for none, 1 for polite, 2 for assertive. Same values as Android. */
    int live;
    int inputType;
    int selectionStart = UNKNOWN;
    int selectionEnd = UNKNOWN;
    /** Null when there is no range or Android calls it indeterminate. */
    Range range;

    boolean collection;
    int rows = UNKNOWN;
    int columns = UNKNOWN;
    boolean item;
    boolean dataSensitive;
    int row = UNKNOWN;
    int column = UNKNOWN;
    int rowSpan = UNKNOWN;
    int columnSpan = UNKNOWN;

    int left;
    int top;
    int right;
    int bottom;

    /** Names from {@link A11yActions}, including the ones that are not sent. */
    final Set<String> actions = new LinkedHashSet<>();
    final List<CustomAction> customActions = new ArrayList<>();
    final List<InlineLink> links = new ArrayList<>();
    InlineLink wholeLink;
    int offeredLinks;
    /** The Mac got only part of this node's text, or none, for lack of space. */
    boolean partial;

    /** This node comes directly before {@code before}, or directly after {@code after}. */
    Key before;
    Key after;

    A11yNode(Key key, Object handle) {
        this(key, handle, new Mark(key.window(), key.realWindow(), key.view()));
    }

    A11yNode(Key key, Object handle, Mark mark) {
        this.key = key;
        this.mark = mark;
        this.handle = handle;
    }

    /** A whole link keeps its role. Shorter spans become actions on the paragraph. */
    void addLink(int start, int end, BooleanSupplier click) {
        addLink(start, end, 0, null, click);
    }

    void addLink(int start, int end, int spanId, String url, BooleanSupplier click) {
        if (start < 0 || start >= end || end > text.length()) {
            return;
        }
        if (start == 0 && end == text.length()) {
            link = true;
            wholeLink = new InlineLink(start, end, spanId, url, click);
        } else {
            links.add(new InlineLink(start, end, spanId, url, click));
        }
    }

    boolean isWindow() {
        return key.view() == WINDOW;
    }

    boolean hasBounds() {
        return right > left && bottom > top;
    }

    /**
     * An invisible node with real bounds is off screen, and so is everything in it. One with no
     * area can be a container that does not clip, so its children still count.
     */
    boolean hidesChildren() {
        return !visible && hasBounds();
    }

    /**
     * Android clears its own password flag when an app reveals the password, so the input type
     * counts too. The values are those of {@code android.text.InputType}.
     */
    boolean isSecret() {
        return editorMasked || hasPasswordSignal();
    }

    boolean hasPasswordSignal() {
        return password || switch (inputType & 0xfff) {
            case 0x81, 0x91, 0xe1, 0x12 -> true; // Text, visible, web and number passwords.
            default -> false;
        };
    }
}
