package org.local.emulatte.guest;

import java.util.List;

/**
 * One input start, even on restart. The keyboard publishes on the main thread. A watch checks
 * identity again before sending, since the editor can change while Android supplies the tree.
 * Keep neither the EditorInfo (which can contain text) nor the input connection.
 */
final class A11yEditor {
    private static volatile A11yEditor sCurrent = new A11yEditor(-1, 0);
    private final int mDisplay;
    private final boolean mPassword;

    private A11yEditor(int display, int inputType) {
        mDisplay = display;
        mPassword = TextInputRules.isPasswordVariation(inputType);
    }

    static A11yEditor start(int display, int inputType) {
        A11yEditor editor = new A11yEditor(display, inputType);
        sCurrent = editor;
        return editor;
    }

    static A11yEditor current() {
        return sCurrent;
    }

    boolean finish() {
        if (sCurrent != this) {
            return false;
        }
        // Distinguish two idle periods if a whole input session overlapped a read.
        sCurrent = new A11yEditor(-1, 0);
        return true;
    }

    void mark(int display, List<A11yNode> windows, A11yIds ids) {
        if (!mPassword || (mDisplay >= 0 && display != mDisplay)) {
            return;
        }
        // EditorInfo.fieldId is optional and is not an accessibility ID. Background windows can
        // remember their own focus. Only consider them if Android reports no focused window.
        boolean known = windows.stream().anyMatch(window -> window.focused);
        for (A11yNode window : windows) {
            if ((!known || window.focused) && !markFocus(window, ids)) {
                // Input may have started before the view tree caught up.
                markFields(window, ids);
            }
        }
    }

    private static boolean markFocus(A11yNode node, A11yIds ids) {
        boolean found = false;
        for (A11yNode child : node.children) {
            found |= markFocus(child, ids);
        }
        // A WebView and its input can both report focus. Keep the page around the field.
        if (!node.isWindow() && node.focused && (!found || node.editable)) {
            boolean field = A11yRole.isField(A11yRole.of(node));
            ids.markSecret(node);
            return field;
        }
        return found;
    }

    private static void markFields(A11yNode node, A11yIds ids) {
        if (node.editable || A11yRole.isField(A11yRole.of(node))) {
            ids.markSecret(node);
        }
        for (A11yNode child : node.children) {
            markFields(child, ids);
        }
    }
}
