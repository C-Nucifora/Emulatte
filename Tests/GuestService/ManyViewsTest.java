package org.local.emulatte.guest;

import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.local.emulatte.lab.VirtualIds;

import java.util.List;

/** Run the fixture's child lists through the guest reader with the host framework doubles. */
final class ManyViewsTest {
    private static int childReads;

    private static final class View extends AccessibilityNodeInfo {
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
            if (id >= 2_400) {
                assert children.size() == 48;
            }
        }

        @Override public String getClassName() {
            return text == null ? "android.widget.LinearLayout" : "android.widget.TextView";
        }
        @Override public List<AccessibilityAction> getActionList() { return List.of(); }
        @Override public AccessibilityNodeInfo getChild(int index, int flags) {
            childReads++;
            return super.getChild(index, flags);
        }
    }

    private static String snapshot(boolean grouped) {
        VirtualIds ids = new VirtualIds(grouped, -1);
        assert ids.children(-2) == null && ids.children(grouped ? 2_450 : 2_400) == null;
        View host = new View(ids, -1);
        assert host.children.size() == (grouped ? 50 : 2_400);
        A11yBridge bridge = new A11yBridge();
        bridge.ids = new A11yIds();
        bridge.windows.put(7, List.of(new AccessibilityWindowInfo(42, 7, host)));
        childReads = 0;
        var tree = new A11yReader(bridge).read(7, new A11yRead(7));
        assert childReads == (grouped ? 2_450 : 2_400);
        assert !tree.truncated() && tree.nodes().size() == 2_401;
        for (int i = 0; i < 2_400; i++) {
            assert tree.nodes().get(i + 1).node.key.view() == i;
        }
        return A11yJson.body(tree);
    }

    public static void main(String[] args) {
        String flat = snapshot(false);
        String grouped = snapshot(true);
        if (!flat.equals(grouped)) {
            throw new AssertionError("Group containers changed the guest snapshot");
        }
    }
}
