package org.local.emulatte.guest;

import java.util.List;

/** One watch read, from before the first Android call through the last announcement. */
final class A11yRead {
    private final int mDisplay;
    private final A11yEditor mEditor = A11yEditor.current();
    private A11yNode.Key mCandidate;

    A11yRead(int display) {
        mDisplay = display;
    }

    boolean current() {
        return mEditor.on(mDisplay) == A11yEditor.current().on(mDisplay);
    }

    A11yTree.Snapshot build(List<A11yNode> windows, A11yIds ids, boolean cut) {
        if (!current()) {
            return null;
        }
        A11yNode.Key key = mEditor.mark(mDisplay, windows);
        // Missing views can make a match look unique.
        mCandidate = cut ? null : key;
        return A11yTree.build(windows, ids, cut);
    }

    /** Check again after encoding. Only accepted snapshots contribute to confirmation. */
    boolean accept(A11ySchedule schedule, A11ySchedule.Work work, A11yIds ids, long now) {
        if (!current()) {
            schedule.editorChanged(now);
            return false;
        }
        schedule.confirm(mCandidate, mEditor.on(mDisplay), work, ids, now);
        return true;
    }
}
