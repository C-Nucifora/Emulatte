package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;

/** The keyboard shares the display, password classification and connection identity, never text. */
final class A11yEditor {
    enum State { NONE, PASSWORD, WEB_VISIBLE }

    private static volatile A11yEditor sCurrent = new A11yEditor(-1, 0);
    private final int mDisplay;
    private final State mState;
    private boolean mMatched;
    private volatile Input mInput;

    // A fresh identity for each usable input connection. Never keep the connection itself.
    static final class Input {
        // Only the keyboard's main thread claims the first confirmed commit.
        boolean requested;
    }

    private A11yEditor(int display, int inputType) {
        mDisplay = display;
        mState = TextInputRules.isPasswordVariation(inputType) ? State.PASSWORD
                : TextInputRules.isPassword(inputType) ? State.WEB_VISIBLE : State.NONE;
    }

    static A11yEditor start(int display, int inputType) {
        A11yEditor previous = sCurrent;
        A11yEditor editor = new A11yEditor(display, inputType);
        sCurrent = editor;
        previous.disconnected();
        return editor;
    }

    static A11yEditor current() {
        return sCurrent;
    }

    void connected(int display) {
        replaceInput(display >= 0 && display == mDisplay && mState == State.NONE ? new Input() : null);
    }

    void disconnected() {
        replaceInput(null);
    }

    private void replaceInput(Input next) {
        Input previous = mInput;
        mInput = next;
        // An edit can hold back a smaller click even while both watches are asleep.
        // No memory changes hands when the editor goes away.
        if (previous != null && previous.requested) {
            synchronized (A11yBudget.SHARED) {
                A11yBudget.SHARED.notifyAll();
            }
        }
    }

    Input input(int display) {
        return display == mDisplay && this == sCurrent ? mInput : null;
    }

    boolean finish() {
        // A delayed finish belongs only to that start, even after a same-type restart.
        if (sCurrent != this) {
            return false;
        }
        start(-1, 0);
        return true;
    }

    State on(int display) {
        return mDisplay == display || mDisplay < 0 ? mState : State.NONE;
    }

    /** A focus event can arrive before the next input connection replaces this editor. */
    synchronized boolean firstMatch() {
        if (mMatched) {
            return false;
        }
        mMatched = true;
        return true;
    }

    /** Mask this read. Return the field only when the observed focus is unambiguous. */
    A11yNode mark(int display, List<A11yNode> windows) {
        State state = on(display);
        if (state == State.NONE) {
            return null;
        }
        long focused = windows.stream().filter(window -> window.focused).count();
        List<A11yNode> fields = new ArrayList<>();
        for (A11yNode window : windows) {
            if (focused == 0 || window.focused) {
                collect(window, fields);
            }
        }
        List<A11yNode> inputs = fields.stream().filter(field -> field.focused).toList();
        // A WebView or button may have focus before the input connection catches up.
        boolean exact = mDisplay == display && focused == 1 && inputs.size() == 1;
        for (A11yNode field : exact ? inputs : fields) {
            if (state == State.PASSWORD
                    || (!field.webRole.isEmpty() && (inputs.isEmpty() || field.focused))) {
                field.editorMasked = true;
            }
        }
        return exact && inputs.get(0).editorMasked ? inputs.get(0) : null;
    }

    private static void collect(A11yNode node, List<A11yNode> fields) {
        if (A11yRole.isField(A11yRole.of(node))) {
            fields.add(node);
        }
        for (A11yNode child : node.children) {
            collect(child, fields);
        }
    }
}
