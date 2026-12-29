package org.local.emulatte.guest;

import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.local.emulatte.lab.VirtualIds;

import java.util.List;

/** Run the fixture's child lists through the guest reader with the host framework doubles. */
final class ManyViewsTest {
    private static int childReads, siblingRequests;

    private static final class View extends AccessibilityNodeInfo {
        View(VirtualIds ids) {
            super(42, -3, null);
            children.add(new AccessibilityNodeInfo(42, -4, "Lab line 1"));
            children.add(new AccessibilityNodeInfo(42, -5, "Count 0"));
            var editor = new AccessibilityNodeInfo(42, -6, "");
            editor.focused = editor.editable = true;
            children.add(editor);
            children.add(new View(ids, -1));
        }

        View(VirtualIds ids, int id) {
            super(42, id, null);
            var range = ids.children(id);
            if (range.length == 0) {
                text = "語".repeat(144);
            }
            for (int child : range) {
                assert ids.parent(child) == id;
                children.add(new View(ids, child));
            }
        }

        @Override public String getClassName() {
            return text == null ? "android.widget.LinearLayout" : "android.widget.TextView";
        }
        @Override public List<AccessibilityAction> getActionList() { return List.of(); }
        @Override public AccessibilityNodeInfo getChild(int index, int flags) {
            childReads++;
            if ((flags & FLAG_PREFETCH_SIBLINGS) != 0) siblingRequests++;
            return super.getChild(index, flags);
        }
    }

    private static String snapshot(boolean grouped, boolean mixed, boolean nested, int expected) {
        VirtualIds ids = new VirtualIds(grouped, mixed, nested, -1);
        assert ids.children(-2) == null && ids.children(expected - 5) == null;
        int[] roots = ids.children(-1);
        if (mixed) {
            assert roots.length == 48 + 24;
            for (int i = 0; i < 48; i++) assert roots[i] == i;
            for (int i = 0; i < 24; i++) {
                int section = roots[48 + i];
                int[] children = ids.children(section);
                assert children.length == 50 && ids.children(children[0]).length == 49;
                assert ids.firstLeaf(section) == 48 + 98 * i;
                assert children[49] == 48 + 98 * i + 97;
            }
        } else if (nested) {
            assert roots.length == 50 && ids.leafCount == 1_600;
            for (int i = 0; i < roots.length; i++) {
                int[] section = ids.children(roots[i]);
                assert section.length == 12 && section[0] == i * 32 && section[1] == i * 32 + 1;
                assert ids.firstLeaf(roots[i]) == i * 32 && ids.lastLeaf(roots[i]) == i * 32 + 31;
                for (int j = 2; j < section.length; j++) {
                    int[] row = ids.children(section[j]);
                    assert row.length == 3 && ids.firstLeaf(section[j]) == row[0]
                            && ids.lastLeaf(section[j]) == row[2];
                }
            }
        } else if (grouped) {
            assert roots.length == 50;
            for (int i = 0; i < roots.length; i++) {
                assert ids.children(roots[i]).length == 48 && ids.firstLeaf(roots[i]) == i * 48;
            }
        } else {
            assert roots.length == 2_400;
        }
        View host = new View(ids);
        A11yBridge bridge = new A11yBridge();
        bridge.ids = new A11yIds();
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, host)));
        childReads = siblingRequests = 0;
        var tree = new A11yReader(bridge).read(7, new A11yRead(7));
        assert childReads + 1 == expected; // Include the root.
        assert siblingRequests == (mixed ? 22 : grouped ? 48 : 0);
        assert !tree.truncated() && tree.nodes().size() == ids.leafCount + 4;
        for (int i = 0; i < ids.leafCount; i++) {
            assert tree.nodes().get(i + 4).node.key.view() == i;
        }
        return A11yJson.body(tree);
    }

    public static void main(String[] args) {
        String flat = snapshot(false, false, false, 2_405);
        assert flat.equals(snapshot(true, false, false, 2_455));
        assert flat.equals(snapshot(false, true, false, 2_453));
        assert flat.equals(snapshot(true, true, false, 2_453));
        snapshot(false, false, true, 2_155);
    }
}
