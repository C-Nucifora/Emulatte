package org.local.emulatte.guest;

import java.util.List;

/** One watch read, from before the first Android call through the last announcement. */
final class A11yRead {
    private final int mDisplay;
    private final A11yEditor mEditor = A11yEditor.current();
    private final boolean mMaskAll;
    private A11yNode.Key mCandidate;

    A11yRead(int display) {
        this(display, false);
    }

    A11yRead(int display, boolean maskAll) {
        mDisplay = display;
        mMaskAll = maskAll;
    }

    boolean current() {
        return mMaskAll || mEditor.on(mDisplay) == A11yEditor.current().on(mDisplay);
    }

    A11yTree.Snapshot build(List<A11yNode> windows, A11yIds ids, boolean cut) {
        if (!current()) {
            return null;
        }
        if (mMaskAll) {
            windows.forEach(A11yRead::maskFields);
            return A11yTree.build(windows, ids, cut);
        }
        A11yNode.Key key = mEditor.mark(mDisplay, windows);
        // Missing views can make a match look unique.
        mCandidate = cut ? null : key;
        return A11yTree.build(windows, ids, cut);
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
        if (!schedule.confirm(mCandidate, mEditor.on(mDisplay), work, ids, now)) {
            return false;
        }
        schedule.accepted(now, mMaskAll);
        return true;
    }
}
