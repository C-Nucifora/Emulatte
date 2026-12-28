package org.local.emulatte.guest;

import java.util.List;
import java.util.function.ToIntFunction;

/** One watch read, from before the first Android call through the last announcement. */
final class A11yRead {
    private final int mDisplay;
    private final A11yEditor mEditor = A11yEditor.current();
    private Object mInput;
    private Object mFocusSession;
    private boolean mRequiresInput;
    private final boolean mMaskAll;
    private A11yNode.Mark mMatch;
    private boolean mImmediate;

    A11yRead(int display) {
        this(display, false);
    }

    A11yRead(int display, boolean maskAll) {
        mDisplay = display;
        mInput = maskAll ? null : mEditor.input(display);
        mMaskAll = maskAll;
    }

    boolean current() {
        return (mMaskAll || editorCurrent()) && (!mRequiresInput || input() != null);
    }

    Object input() {
        return mEditor.input(mDisplay) == mInput ? mInput : null;
    }

    void discardInput() {
        mInput = null;
    }

    /** Only a frame that carries a typing hint depends on this exact input connection. */
    void requireInput() {
        mRequiresInput = true;
    }

    boolean editorCurrent() {
        return mEditor.on(mDisplay) == A11yEditor.current().on(mDisplay);
    }

    /** Only a complete frame from an ordinary editor state can promote a focus request. */
    void complete(Object session) {
        if (!mMaskAll && mEditor.on(mDisplay) == A11yEditor.State.NONE) {
            mFocusSession = session;
        }
    }

    Object focusSession() {
        return editorCurrent() ? mFocusSession : null;
    }

    A11yTree.Snapshot build(List<A11yNode> windows, A11yIds ids, boolean cut) {
        return build(windows, ids, cut, item -> ids.of(item.node.key));
    }

    A11yTree.Snapshot build(List<A11yNode> windows, A11yIds ids, boolean cut,
            ToIntFunction<A11yTree.Item> number) {
        if (!current()) {
            return null;
        }
        if (mMaskAll) {
            windows.forEach(A11yRead::maskFields);
            return A11yTree.build(windows, ids, cut, number);
        }
        A11yNode field = mEditor.mark(mDisplay, windows);
        mMatch = field == null ? null : field.mark;
        mImmediate = field != null && (field.compose || field.inputType == 0);
        return A11yTree.build(windows, ids, cut, number);
    }

    private static void maskFields(A11yNode node) {
        if (A11yRole.isField(A11yRole.of(node))) {
            node.editorMasked = true;
        }
        node.children.forEach(A11yRead::maskFields);
    }

    /** Check again after encoding. Only accepted snapshots contribute to confirmation. */
    boolean accept(A11ySchedule schedule, A11ySchedule.Work work, A11yIds ids, long now) {
        if (!current()) {
            schedule.rejected(now);
            return false;
        }
        // A revealed Compose or untyped field can lose its only signal as soon as focus moves.
        // Protect the first exact match even if another part of the tree was cut. A
        // second field seen under the same editor must still pass the settled check.
        if (mMatch != null && mEditor.firstMatch() && mImmediate && ids.markSecret(mMatch)) {
            // Overflow changed the policy for fields already encoded.
            schedule.request(now);
            return false;
        }
        // A missing sibling disqualifies typing hints, but the keyboard can
        // still identify the same password field on the settled read.
        if (!schedule.confirm(mMatch, mEditor.on(mDisplay), work, ids, now)) {
            return false;
        }
        schedule.accepted(now, mMaskAll);
        return true;
    }
}
