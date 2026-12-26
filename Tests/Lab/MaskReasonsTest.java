package org.local.emulatte.guest;

import java.util.List;

/** Runs on the host with the patched lab classes only. */
public final class MaskReasonsTest {
    public static void main(String[] args) {
        A11yIds ids = A11yIds.forSession();
        A11yEditor.start(-1, 0x8081);
        check(ids, 5, false, false, "none", "ambiguous");
        A11yEditor.start(7, 0x8001);
        check(ids, 5, false, false, "none", "none");
        check(ids, 5, false, true, "none", "fallback");

        // A password report can arrive while the tree still has ordinary focus.
        A11yEditor.start(7, 0x8081);
        check(ids, 5, false, false, "saved", "exact");
        A11yEditor.start(7, 0x8001);
        check(ids, 5, false, false, "remembered", "none");
        check(A11yIds.forSession(), 5, false, false, "carried", "none");
        check(new A11yIds(), 3, true, false, "signal", "none");
    }

    private static void check(A11yIds ids, int id, boolean password, boolean fallback,
            String source, String editor) {
        A11yNode root = new A11yNode(new A11yNode.Key(1, A11yNode.WINDOW), null);
        A11yNode field = new A11yNode(new A11yNode.Key(1, id), null);
        root.children.add(field);
        root.focused = field.focused = field.editable = field.compose = true;
        field.password = password;
        field.text = "LabOnly729";
        A11yRead read = new A11yRead(7, fallback);
        String body = A11yJson.body(read.build(List.of(root), ids, false));
        assert read.accept(new A11ySchedule(0), A11ySchedule.Work.READ, ids, 0);
        assert source.equals(ids.labSource(field)) : source;
        assert editor.equals(read.labEditor(field)) : editor;
        assert body.contains(field.text) == (source.equals("none") && editor.equals("none"));
    }
}
