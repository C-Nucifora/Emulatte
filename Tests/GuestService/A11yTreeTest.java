package org.local.emulatte.guest;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.function.Consumer;

/** Host-JVM tests for the accessibility tree. Run them with run.sh, which needs only a JDK. */
final class A11yTreeTest {
    private static final String BULLETS = "••••";

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("role: Android classes", () -> {
            String[][] table = {
                {"android.widget.Button", "button"}, {"android.widget.ImageButton", "button"},
                {"android.widget.CheckBox", "checkbox"}, {"android.widget.Switch", "switch"},
                {"android.widget.ToggleButton", "switch"}, {"android.widget.RadioButton", "radio"},
                {"android.widget.ImageView", "image"}, {"android.widget.SeekBar", "slider"},
                {"android.widget.ProgressBar", "progress"}, {"android.widget.Spinner", "popup"},
                {"android.widget.TabWidget", "tabs"}, {"android.app.ActionBar$Tab", "tab"},
                {"android.widget.ListView", "list"}, {"android.widget.GridView", "grid"},
                {"androidx.recyclerview.widget.RecyclerView", "list"},
                {"android.widget.ScrollView", "scroll"}, {"android.app.AlertDialog", "dialog"},
                {"android.widget.PopupMenu", "menu"}, {"android.view.MenuItem", "menuItem"},
                {"android.widget.Toolbar", "toolbar"}, {"android.webkit.WebView", "web"},
                {"android.widget.EditText", "textField"}, {"com.example.Custom", "unknown"},
            };
            for (String[] row : table) {
                equal(row[1], role(n -> n.className = row[0]));
            }
        });
        test("role: web roles win over the class", () -> {
            String[][] table = {
                {"rootWebArea", "web"}, {"link", "link"}, {"heading", "heading"},
                {"checkBox", "checkbox"}, {"popUpButton", "popup"}, {"tabList", "tabs"},
                {"gridCell", "cell"}, {"table", "grid"}, {"progressIndicator", "progress"},
                {"image", "image"}, {"staticText", "text"}, {"genericContainer", "text"},
            };
            for (String[] row : table) {
                equal(row[1], role(n -> {
                    n.className = "android.view.View";
                    n.webRole = row[0];
                    n.text = "x";
                }));
            }
        });
        test("role: properties decide when the class says nothing", () -> {
            equal("text", role(n -> n.text = "x"));
            equal("heading", role(n -> { n.text = "x"; n.heading = true; }));
            equal("link", role(n -> { n.text = "x"; n.link = true; }));
            equal("checkbox", role(n -> n.checkable = true));
            equal("scroll", role(n -> n.scrollable = true));
            equal("list", role(n -> n.collection = true));
            equal("grid", role(n -> { n.collection = true; n.rows = 2; n.columns = 3; }));
            equal("cell", role(n -> n.item = true));
            equal("progress", role(n -> n.range = new A11yNode.Range(0, 1, 0)));
            equal("slider", role(n -> {
                n.range = new A11yNode.Range(0, 1, 0);
                n.actions.add(A11yActions.SET_PROGRESS);
            }));
            equal("switch", role(n -> { n.checkable = true; n.roleDescription = "Switch"; }));
            equal("tab", role(n -> n.roleDescription = "Tab"));
            equal("button", role(n -> {
                n.className = "android.widget.ImageView";
                n.clickable = true;
            }));
        });
        test("role: Compose switches and tabs in another language", () -> {
            A11yNode node = view(1);
            node.compose = true;
            node.checkable = true;
            equal("checkbox", A11yRole.of(node));
            node.roleDescription = "Schalter";
            equal("switch", A11yRole.of(node));
            node.roleDescription = "Onglet";
            node.checkable = false;
            node.selected = true;
            equal("tab", A11yRole.of(node));
            node.selected = false;
            node.clickable = true;
            equal("tab", A11yRole.of(node));
            node.compose = false;
            equal("unknown", A11yRole.of(node));
        });
        test("role: a specific control keeps its role as a heading or an item", () -> {
            equal("button", role(n -> {
                n.className = "android.widget.Button";
                n.text = "x";
                n.heading = true;
                n.item = true;
            }));
        });
        test("role: text fields come from the editable flag, not the class alone", () -> {
            equal("textField", role(n -> n.editable = true));
            equal("textArea", role(n -> { n.editable = true; n.multiLine = true; }));
            A11yNode container = view(1);
            container.className = "android.widget.EditText";
            container.children.add(view(2));
            equal("group", A11yRole.of(container));
        });
        test("role: a list of tabs is a tab bar", () -> {
            A11yNode bar = view(1);
            bar.collection = true;
            bar.children.addAll(List.of(tab(2), tab(3)));
            equal("tabs", only(bar).role);
        });

        test("headers: follow explicit axes and spans through wrappers in either order", () -> {
            A11yNode grid = table(1);
            A11yNode cell = cell(2, 2, 1, "cell", "42");
            A11yNode row = cell(3, 1, 3, "rowHeader", "March");
            row.rowSpan = 2;
            row.heading = true;
            A11yNode column = cell(4, 4, 1, "columnHeader", "Revenue");
            A11yNode group = view(5);
            group.description = "Sales";
            group.children.addAll(List.of(row, column));
            grid.children.addAll(List.of(cell, group));
            A11yTree.Snapshot snapshot = build(grid);
            A11yTree.Item value = snapshot.nodes().get(2);
            equal(snapshot.nodes().get(4).id, value.rowHeader);
            equal(snapshot.nodes().get(5).id, value.columnHeader);
            equal("heading", snapshot.nodes().get(4).role);
            String json = A11yJson.body(snapshot);
            check(json.contains("\"header\":\"row\"") && json.contains("\"header\":\"column\""));
            check(json.contains("\"rowHeader\":5,\"columnHeader\":6"));
            cell.rowSpan = 2;
            equal(A11yNode.UNKNOWN, only(grid).children.get(0).rowHeader);
        });
        test("headers: a zero span covers no part of a row or column", () -> {
            A11yNode grid = table(1);
            A11yNode item = cell(2, 1, 1, "menuItem", "Delete");
            item.rowSpan = item.columnSpan = 0;
            grid.children.addAll(List.of(item, cell(3, 1, 0, "rowHeader", "March"),
                    cell(4, 0, 1, "columnHeader", "Name")));
            A11yTree.Item value = only(grid).children.get(0);
            equal(A11yNode.UNKNOWN, value.rowHeader);
            equal(A11yNode.UNKNOWN, value.columnHeader);
        });
        test("headers: the opposite axis cannot supply a label", () -> {
            A11yNode grid = table(1);
            grid.children.addAll(List.of(cell(2, 1, 2, "cell", "42"),
                    cell(3, 0, 2, "rowHeader", "March"),
                    cell(4, 1, 0, "columnHeader", "Revenue")));
            A11yTree.Item value = only(grid).children.get(0);
            equal(A11yNode.UNKNOWN, value.rowHeader);
            equal(A11yNode.UNKNOWN, value.columnHeader);
        });
        test("headers: a cell before the start of a header range is outside it", () -> {
            A11yNode grid = table(1);
            grid.children.addAll(List.of(cell(2, 1, 1, "cell", "42"),
                    cell(3, 2, 0, "rowHeader", "March"),
                    cell(4, 0, 2, "columnHeader", "Revenue")));
            A11yTree.Item value = only(grid).children.get(0);
            equal(A11yNode.UNKNOWN, value.rowHeader);
            equal(A11yNode.UNKNOWN, value.columnHeader);
        });
        test("headers: neither end of a span wraps past the largest index", () -> {
            A11yNode grid = table(1);
            A11yNode item = cell(2, 1, 1, "cell", "42");
            item.rowSpan = Integer.MAX_VALUE;
            A11yNode column = cell(3, 0, 1, "columnHeader", "Revenue");
            column.columnSpan = Integer.MAX_VALUE;
            grid.children.addAll(List.of(item, column, cell(4, 1, 0, "rowHeader", "March")));
            A11yTree.Item table = only(grid);
            equal(A11yNode.UNKNOWN, table.children.get(0).rowHeader);
            equal(table.children.get(1).id, table.children.get(0).columnHeader);
        });
        test("headers: skip ambiguous axes unless Android supplies a direct label", () -> {
            A11yNode grid = table(1);
            A11yNode cell = cell(2, 0, 0, "gridCell", "42");
            A11yNode heading = cell(3, 0, 1, "cell", "Heading");
            heading.heading = true;
            grid.children.addAll(List.of(cell, heading));
            check(!A11yJson.body(build(grid)).contains("header"));
            A11yNode one = cell(4, 0, 2, "rowHeader", "One");
            A11yNode two = cell(5, 0, 3, "rowHeader", "Two");
            grid.children.addAll(List.of(one, two));
            equal(A11yNode.UNKNOWN, only(grid).children.get(0).rowHeader);
            cell.labeledBy = one.key;
            A11yTree.Item table = only(grid);
            equal(table.children.get(2).id, table.children.get(0).rowHeader);
        });
        test("headers: no references to private, missing, nested or embedded items", () -> {
            for (Consumer<A11yNode> hide : List.<Consumer<A11yNode>>of(
                    n -> n.password = true, n -> n.editorMasked = true, n -> n.editable = true,
                    n -> n.visible = false, n -> n.dataSensitive = true)) {
                A11yNode grid = table(1);
                A11yNode cell = cell(2, 0, 1, "cell", "42");
                A11yNode header = cell(3, 0, 0, "rowHeader", "private");
                hide.accept(header);
                grid.children.addAll(List.of(cell, header));
                String json = A11yJson.body(build(grid));
                check(!json.contains("rowHeader") && !json.contains("\"header\""));
                if (header.isSecret() || !header.visible) {
                    check(!json.contains("private"));
                }
            }
            A11yNode grid = table(1);
            A11yNode cell = cell(2, 0, 1, "cell", "42");
            A11yNode nested = table(3);
            nested.children.add(cell(4, 0, 0, "rowHeader", "Nested"));
            A11yNode embedded = new A11yNode(new A11yNode.Key(1, 2, 5), null);
            embedded.item = true;
            embedded.webRole = "columnHeader";
            embedded.column = embedded.columnSpan = 1;
            grid.children.addAll(List.of(cell, nested, embedded));
            String json = A11yJson.body(build(grid));
            check(!json.contains("rowHeader") && !json.contains("columnHeader"));

            // Menus and tab bars have their own collection indices even with positive spans.
            A11yNode menu = view(6);
            menu.webRole = "menu";
            menu.collection = true;
            menu.children.add(cell(7, 0, 0, "menuItem", "Delete"));
            A11yNode tabs = view(8);
            tabs.webRole = "tabList";
            tabs.collection = true;
            tabs.children.add(cell(9, 0, 0, "tab", "Recent"));
            cell.children.addAll(List.of(menu, tabs));
            grid.children.add(cell(10, 0, 0, "columnHeader", "Name"));
            A11yTree.Item tools = only(grid).children.get(0);
            equal(2, tools.children.size());
            for (A11yTree.Item collection : tools.children) {
                equal(A11yNode.UNKNOWN, collection.children.get(0).columnHeader);
            }
        });
        test("headers: a direct label can name an unindexed header until it is pruned", () -> {
            A11yNode grid = table(1);
            A11yNode cell = cell(2, 1, 1, "cell", "42");
            A11yNode header = text(3, "Revenue");
            header.webRole = "columnHeader";
            cell.labeledBy = header.key;
            grid.children.addAll(List.of(cell, header));
            String json = A11yJson.body(build(grid));
            check(json.contains("\"header\":\"column\"") && json.contains("\"columnHeader\":4"));
            for (int i = 4; i <= A11yTree.MAX_NODES; i++) {
                grid.children.add(1, text(i, "filler"));
            }
            A11yTree.Snapshot cut = build(grid);
            check(cut.truncated() && !A11yJson.body(cut).contains("columnHeader"));
        });
        test("headers: no association on a masked or sensitive recipient", () -> {
            A11yNode grid = table(1);
            A11yNode cell = cell(2, 0, 1, "cell", "42");
            grid.children.addAll(List.of(cell, cell(3, 0, 0, "rowHeader", "March")));
            cell.dataSensitive = true;
            check(!A11yJson.body(build(grid)).contains("rowHeader"));
            cell.dataSensitive = false;
            cell.password = true;
            check(!A11yJson.body(build(grid)).contains("rowHeader"));
        });

        test("prune: wrappers fold and their children move up in order", () -> {
            A11yNode outer = view(1);
            A11yNode inner = view(2);
            // Android offers accessibility focus on every view, so it does not count.
            inner.actions.add(A11yActions.A11Y_FOCUS);
            inner.selected = true;
            inner.children.addAll(List.of(text(3, "a"), text(4, "b")));
            outer.children.addAll(List.of(inner, text(5, "c")));
            A11yTree.Snapshot tree = build(outer);
            equal(List.of("a", "b", "c"),
                    tree.roots().get(0).children.stream().map(child -> child.value).toList());
        });
        test("prune: a layout stays if it says or does something", () -> {
            List<Consumer<A11yNode>> reasons = List.of(
                    n -> n.description = "x", n -> n.title = "x", n -> n.state = "x",
                    n -> n.tooltip = "x", n -> n.focusable = true, n -> n.live = 1,
                    n -> n.expanded = 0, n -> n.item = true, n -> n.actions.add("click"),
                    n -> n.customActions.add(new A11yNode.CustomAction(0x7f000001, "x")));
            for (Consumer<A11yNode> reason : reasons) {
                A11yNode layout = view(1);
                layout.children.add(text(2, "a"));
                reason.accept(layout);
                equal(1, build(layout).roots().get(0).children.get(0).children.size());
            }
        });
        test("prune: off-screen subtrees go, but an empty container keeps its children", () -> {
            A11yNode page = view(1);
            page.visible = false;
            page.children.add(text(2, "hidden"));
            A11yNode empty = view(3);
            empty.visible = false;
            empty.right = empty.bottom = 0;
            empty.children.add(text(4, "shown"));
            A11yTree.Snapshot tree = build(page, empty);
            equal(2, tree.nodes().size());
            equal("shown", tree.nodes().get(1).value);
        });
        test("bounds: a container without an area takes that of its children", () -> {
            A11yNode group = view(1);
            group.description = "x";
            group.right = group.bottom = 0;
            group.children.addAll(List.of(at(text(2, "a"), 5, 6, 20, 30),
                    at(text(3, "b"), 10, 2, 40, 9), at(text(4, "c"), 0, 0, 0, 0)));
            A11yTree.Item item = only(group);
            equal(List.of(5, 2, 40, 30), List.of(item.left, item.top, item.right, item.bottom));
        });

        test("order: a hint moves only the view that has it", () -> {
            A11yNode[] n = {text(1, "a"), text(2, "b"), text(3, "c"), text(4, "d")};
            n[3].before = n[0].key;
            equal(List.of("d", "a", "b", "c"), values(n));
            n[3].before = null;
            n[0].after = n[2].key;
            equal(List.of("b", "c", "a", "d"), values(n));
        });
        test("order: a chain of hints is followed, across branches too", () -> {
            // The first pass of moves gets this one wrong.
            A11yNode[] n = {text(1, "a"), text(2, "b"), text(3, "c")};
            n[1].before = n[2].key;
            n[2].before = n[0].key;
            equal(List.of("b", "c", "a"), values(n));

            A11yNode left = view(1);
            left.description = "left";
            left.children.add(text(2, "a"));
            A11yNode right = view(3);
            right.description = "right";
            right.children.add(text(4, "b"));
            right.children.get(0).before = left.children.get(0).key;
            equal("right", build(left, right).roots().get(0).children.get(0).label);
        });
        test("order: contradictory and unknown hints lose nothing", () -> {
            A11yNode[] n = {text(1, "a"), text(2, "b")};
            n[0].after = n[1].key;
            n[1].after = n[0].key;
            n[0].before = new A11yNode.Key(1, 99);
            equal(2, values(n).size());
        });

        test("ids: a view keeps its number and numbers are not reused", () -> {
            A11yIds ids = new A11yIds();
            A11yTree.Snapshot first = A11yTree.build(
                    List.of(window(text(7, "a"), text(8, "b"))), ids, false);
            A11yTree.Snapshot second = A11yTree.build(
                    List.of(window(text(9, "c"), text(8, "changed"))), ids, false);
            equal(List.of(1, 2, 3), idsOf(first));
            equal(List.of(1, 4, 3), idsOf(second));
            A11yTree.Snapshot third = A11yTree.build(
                    List.of(window(text(7, "a"))), ids, false);
            equal(List.of(1, 2), idsOf(third));
        });
        test("ids: the same view number in another window is another view", () -> {
            A11yIds ids = new A11yIds();
            check(ids.of(new A11yNode.Key(1, 5)) != ids.of(new A11yNode.Key(2, 5)));
        });
        test("ids: past the limit only views on some display are kept", () -> {
            A11yIds ids = new A11yIds(3);
            A11yNode.Key[] keys = new A11yNode.Key[5];
            for (int i = 0; i < keys.length; i++) {
                keys[i] = new A11yNode.Key(1, i);
            }
            ids.of(keys[0]);
            ids.shown(0, List.of(keys[0]));
            ids.of(keys[1]);
            ids.shown(4, List.of(keys[1]));
            ids.of(keys[2]);
            ids.of(keys[3]);
            ids.shown(4, List.of(keys[1], keys[3]));
            equal(List.of(1, 2, 4), List.of(ids.of(keys[0]), ids.of(keys[1]), ids.of(keys[3])));
            equal(5, ids.of(keys[2]));
        });

        test("ids: only reciprocal embedded children may change window", () -> {
            A11yNode.Key root = new A11yNode.Key(1, A11yNode.WINDOW);
            A11yNode.Key parent = new A11yNode.Key(1, 12);
            A11yNode.Key embedded = new A11yNode.Key(1, 2, 13);
            A11yNode.Key foreign = new A11yNode.Key(2, 13);
            check(root.accepts(parent, false, false, 0));
            check(!root.accepts(foreign, false, false, 0));
            check(!root.accepts(embedded, true, true, A11yNode.WINDOW));
            check(!parent.accepts(foreign, true, true, 12));
            check(!parent.accepts(embedded, false, true, 12));
            check(!parent.accepts(embedded, true, false, 12));
            check(!parent.accepts(embedded, true, true, 99));
            check(parent.accepts(embedded, true, true, 12));
            check(embedded.accepts(new A11yNode.Key(1, 2, 14), false, false, 0));
            check(!embedded.accepts(parent, false, false, 0));
            check(!parent.accepts(root, false, false, 0));
            A11yIds ids = new A11yIds();
            ids.markSecret(new A11yNode(embedded, null).mark);
            check(!ids.isSecret(new A11yNode(foreign, null)));
            check(ids.of(embedded) != ids.of(foreign));
        });
        test("ids: a slow password read can finish after the next session marks a collision", () -> {
            A11yIds slow = A11yIds.forSession();
            A11yIds current = A11yIds.forSession();
            A11yNode.Field field = new A11yNode.Field(A11yNode.WINDOW, 71);
            current.markSecret(new A11yNode.Mark(88, field, 12));
            current.markSecret(new A11yNode.Mark(88, field, 13));
            A11yNode revealed = new A11yNode(new A11yNode.Key(14, 71), null,
                    new A11yNode.Mark(88, field, 14));
            revealed.text = "private";
            check(!current.isSecret(revealed));
            // The password from window 11 now has registration 14. Its old read arrives last.
            A11yNode.Mark delayed = new A11yNode.Mark(88, field, 11);
            check(slow.markSecret(delayed));
            check(!slow.markSecret(delayed));
            String body = A11yJson.body(A11yTree.build(List.of(window(revealed)), current, false));
            check(!body.contains("private") && body.contains("•••••••"));
            check(!current.isSecret(new A11yNode(new A11yNode.Key(14, 72), null,
                    new A11yNode.Mark(88, new A11yNode.Field(A11yNode.WINDOW, 72), 14))));
            check(!current.isSecret(new A11yNode(new A11yNode.Key(14, 71), null,
                    new A11yNode.Mark(89, field, 14))));
        });
        test("ids: registrations share the host budget and repeat reads cost nothing", () -> {
            A11yIds ids = new A11yIds();
            A11yNode.Field field = new A11yNode.Field(1, 2);
            for (int i = 1; i <= A11yIds.MAX_SECRETS; i++) {
                A11yNode.Mark mark = new A11yNode.Mark(1, field, i);
                check(!ids.markSecret(mark));
                check(!ids.markSecret(mark));
            }
            A11yNode other = view(3);
            other.editable = true;
            check(!ids.isSecret(other));
            check(ids.markSecret(new A11yNode.Mark(1, field, A11yIds.MAX_SECRETS + 1)));
            check(ids.isSecret(other));
            A11yNode.Mark overflow = new A11yNode.Mark(1, field, A11yIds.MAX_SECRETS + 1);
            check(ids.isSecret(new A11yNode(new A11yNode.Key(overflow.window(), 2), null, overflow)));
            check(!ids.isSecret(view(4)));
        });
        test("ids: a full page cannot exhaust the browser window", () -> {
            A11yIds ids = new A11yIds();
            for (int i = 1; i <= 6000; i++) {
                ids.markSecret(new A11yNode.Mark(1, 1, i));
            }
            A11yNode address = view(9000);
            address.editable = true;
            check(!ids.isSecret(address));
        });
        test("ids: overflow covers even earlier fields but only in one window", () -> {
            A11yIds ids = new A11yIds();
            for (int i = 1; i <= A11yIds.MAX_SECRETS; i++) {
                ids.markSecret(new A11yNode.Mark(1, 1, i));
            }
            ids.markSecret(new A11yNode.Mark(1, 1, 1));
            A11yNode field = text(9000, "secret");
            field.editable = true;
            check(!ids.isSecret(field));
            A11yNode last = view(9001);
            last.password = true;
            A11yNode button = text(9002, "Sign in");
            button.className = "android.widget.Button";
            String body = A11yJson.body(A11yTree.build(List.of(window(field, last, button)), ids, false));
            check(!body.contains("secret") && body.contains("Sign in"));
            A11yNode later = view(9003);
            later.editable = true;
            check(ids.isSecret(later));
            A11yNode other = new A11yNode(new A11yNode.Key(2, 9003), null);
            other.editable = true;
            check(!ids.isSecret(other));
        });
        test("ids: per-window overflow preserves earlier passwords even as labels", () -> {
            A11yIds ids = new A11yIds();
            for (int i = 1; i <= A11yIds.MAX_SECRETS + 1; i++) {
                ids.markSecret(new A11yNode.Mark(1, 1, i));
            }
            A11yNode first = text(1, "first password");
            A11yNode last = text(A11yIds.MAX_SECRETS, "last password");
            A11yNode extra = text(A11yIds.MAX_SECRETS + 1, "ordinary label");
            String body = A11yJson.body(A11yTree.build(
                    List.of(window(first, last, extra)), ids, false));
            check(!body.contains("first password") && !body.contains("last password"));
            check(body.contains("ordinary label"));
            extra.password = true;
            check(ids.isSecret(extra));
            // The full set is still eligible for collapse under global pressure.
            for (int i = 1; i <= A11yIds.MAX_TOTAL_SECRETS - A11yIds.MAX_SECRETS + 1; i++) {
                ids.markSecret(new A11yNode.Mark(i + 1, i + 1, 1));
            }
            check(!ids.isSecret(view(1)));
            A11yNode field = view(1);
            field.editable = true;
            check(ids.isSecret(field));
        });
        test("ids: the largest window collapses even when it is newer", () -> {
            A11yIds ids = new A11yIds();
            // Keep 20,000 ordinary login windows exact. Fill the rest with one larger window.
            for (int w = 1; w <= 20_000; w++) {
                for (int i = 1; i <= 3; i++) {
                    ids.markSecret(new A11yNode.Mark(w, w, i));
                }
            }
            int large = 20_001;
            for (int i = 1; i <= A11yIds.MAX_TOTAL_SECRETS - 60_000; i++) {
                check(!ids.markSecret(new A11yNode.Mark(large, large, i)));
            }
            A11yNode first = new A11yNode(new A11yNode.Key(large, 9000), null);
            first.text = "private";
            first.editable = true;
            A11yNode root = new A11yNode(new A11yNode.Key(large, A11yNode.WINDOW), null);
            root.children.add(first);
            A11yNode last = view(4);
            last.password = true;
            check(!ids.isSecret(first));
            String body = A11yJson.body(A11yTree.build(List.of(root, window(last)), ids, false));
            check(!body.contains("private"));
            equal(large, ids.markedWindows());
            for (int w = 1; w <= 20_000; w++) {
                A11yNode ordinary = new A11yNode(new A11yNode.Key(w, 5), null);
                ordinary.editable = true;
                check(!ids.isSecret(ordinary));
                check(ids.isSecret(new A11yNode(new A11yNode.Key(w, 2), null)));
            }
        });
        test("ids: collapsed windows count towards the total", () -> {
            A11yIds ids = new A11yIds();
            for (int w = 1; w <= A11yIds.MAX_TOTAL_SECRETS; w++) {
                ids.markSecret(new A11yNode.Mark(w, w, 1));
                ids.markSecret(new A11yNode.Mark(w, w, 2));
            }
            int extra = A11yIds.MAX_TOTAL_SECRETS + 1;
            check(ids.markSecret(new A11yNode.Mark(extra, extra, 1)));
            equal(A11yIds.MAX_TOTAL_SECRETS, ids.markedWindows());
            A11yNode field = new A11yNode(new A11yNode.Key(extra, 2), null);
            check(!ids.isSecret(field));
            field.editable = true;
            check(ids.isSecret(field));
            check(!ids.markSecret(field.mark));
        });
        test("ids: keyboard overflow discards the already encoded snapshot", () -> {
            A11yIds ids = new A11yIds();
            for (int i = 1; i <= A11yIds.MAX_SECRETS; i++) {
                ids.markSecret(new A11yNode.Mark(1, 1, i));
            }
            A11yNode.Mark key = new A11yNode.Mark(1, 1, 9000);
            A11ySchedule schedule = new A11ySchedule(0);
            A11yEditor.State state = A11yEditor.State.PASSWORD;
            check(schedule.confirm(key, state, schedule.take(0), ids, 0));
            check(!schedule.confirm(key, state, schedule.take(500), ids, 500));
            check(schedule.confirm(key, state, A11ySchedule.Work.REREAD, ids, 1000));
        });
        test("ids: pruning a number never drops a password mark", () -> {
            A11yIds ids = A11yIds.forSession();
            A11yNode field = text(7001, BULLETS);
            field.password = true;
            check(ids.isSecret(field));
            int old = ids.of(field.key);
            for (int i = 0; i < A11yIds.MAX_KEPT; i++) {
                ids.of(new A11yNode.Key(2, i));
            }
            ids.shown(0, List.of());
            check(ids.of(field.key) != old);
            for (A11yIds session : List.of(ids, A11yIds.forSession())) {
                A11yNode revealed = text(7001, "hidden");
                String body = A11yJson.body(A11yTree.build(List.of(window(revealed)), session, false));
                check(!body.contains("hidden") && body.contains("••••••"));
            }
        });

        test("limit: nodes, depth, strings and total text are cut and reported", () -> {
            A11yNode[] many = new A11yNode[A11yTree.MAX_NODES];
            for (int i = 0; i < many.length; i++) {
                many[i] = text(i, "x");
            }
            check(build(many).truncated());
            equal(A11yTree.MAX_NODES, build(many).nodes().size());
            many = Arrays.copyOf(many, many.length - 1);
            check(!build(many).truncated());

            A11yNode top = text(1, "x");
            A11yNode last = top;
            for (int i = 2; i < A11yTree.MAX_DEPTH; i++) {
                A11yNode next = text(i, "x");
                last.children.add(next);
                last = next;
            }
            equal(A11yTree.MAX_DEPTH, build(top).nodes().size());
            check(!build(top).truncated());
            last.children.add(text(999, "x"));
            equal(A11yTree.MAX_DEPTH, build(top).nodes().size());
            check(build(top).truncated());

            A11yNode[] wordy = new A11yNode[300];
            for (int i = 0; i < wordy.length; i++) {
                wordy[i] = text(i, "x".repeat(A11yTree.MAX_STRING_BYTES));
            }
            check(build(wordy).truncated());
            equal(1 + A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES,
                    build(wordy).nodes().size());
        });
        test("limit: the last node spends only the text left for the snapshot", () -> {
            // Leave 100 bytes for a node that has far more in every field.
            A11yNode[] nodes = new A11yNode[A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES + 2];
            int last = nodes.length - 2;
            for (int i = 0; i < last; i++) {
                nodes[i] = text(i + 1, "x".repeat(A11yTree.MAX_STRING_BYTES - (i == 0 ? 100 : 0)));
            }
            nodes[last + 1] = text(last + 2, "Little room");
            String emoji = "😀".repeat(100);
            for (String start : List.of("", "a", "é", "語")) {
                A11yNode node = nodes[last] = text(last + 1, start + emoji);
                node.hint = node.state = node.tooltip = node.containerTitle = "é".repeat(100);
                node.customActions.add(new A11yNode.CustomAction(0x7f000001, "Archive"));
                node.addLink(0, start.length() + 2, () -> true);
                A11yTree.Snapshot tree = build(nodes);
                A11yTree.Item item = tree.nodes().get(last + 1);
                check(tree.truncated() && item.truncated && item.node == node);
                int room = 100 - start.getBytes(StandardCharsets.UTF_8).length;
                equal(start + emoji.substring(0, room / 4 * 2), item.value);
                check(sent(tree) <= A11yTree.MAX_TEXT_BYTES);
                check(sent(tree) > A11yTree.MAX_TEXT_BYTES - 4);
                check(item.customActions.isEmpty() && node.offeredLinks == 0);
            }
        });
        test("limit: a lone surrogate costs the encoder's replacement bytes", () -> {
            for (String lone : List.of("\uD800", "\uDC00")) {
                // The error appears in both the help text and the error field.
                String error = lone + "é";
                int room = 3 + 2 * error.getBytes(StandardCharsets.UTF_8).length;
                int last = A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES;
                A11yNode[] nodes = new A11yNode[last + 1];
                for (int i = 0; i < last; i++) {
                    nodes[i] = text(i + 1, "x".repeat(A11yTree.MAX_STRING_BYTES - (i == 0 ? room : 0)));
                }
                nodes[last] = text(last + 1, "語");
                nodes[last].error = error;
                A11yTree.Snapshot tree = build(nodes);
                equal(error, tree.nodes().get(last + 1).help);
                equal(error, tree.nodes().get(last + 1).error);
                equal(A11yTree.MAX_TEXT_BYTES, sent(tree));
                check(!tree.truncated());
            }
        });
        test("limit: an action needs room for itself and some of its label", () -> {
            A11yNode[] nodes = new A11yNode[A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES + 1];
            int last = nodes.length - 1;
            for (int i = 0; i < last; i++) {
                nodes[i] = text(i + 1, "x".repeat(A11yTree.MAX_STRING_BYTES - (i == 0 ? 102 : 0)));
            }
            // Each action costs 40 bytes besides its label.
            for (int left : new int[] {3, 4, 8, 49}) {
                A11yNode node = nodes[last] = text(last + 1, "x".repeat(102 - 40 - left));
                node.addLink(0, 1, () -> true);
                node.customActions.add(new A11yNode.CustomAction(0x7f000001, "😀😀"));
                A11yTree.Snapshot tree = build(nodes);
                A11yTree.Item item = tree.nodes().get(last + 1);
                equal(switch (left) {
                    case 3 -> "";
                    case 4 -> "😀";
                    case 8 -> "😀😀";
                    default -> "😀😀x";
                }, String.join("", item.customActions.stream().map(A11yNode.CustomAction::label).toList()));
                equal(left == 49 ? 1 : 0, node.offeredLinks);
                equal(left < 49, item.truncated);
                check(sent(tree) <= A11yTree.MAX_TEXT_BYTES);
            }
        });
        test("limit: a reply that is too large loses whole nodes from the end", () -> {
            A11yNode grid = table(1);
            A11yNode row = cell(2, 0, 0, "rowHeader", "März 😀 語");
            A11yNode field = cell(3, 0, 1, "cell", "\u0001\"\\");
            A11yNode label = cell(4, 0, 2, "cell", "Größe");
            A11yNode column = cell(5, 1, 1, "columnHeader", "合計");
            column.columnSpan = 1;
            label.focused = true;
            field.labeledBy = label.key;
            grid.children.addAll(List.of(row, field, label, column));
            A11yNode back = new A11yNode(new A11yNode.Key(2, A11yNode.WINDOW), null);
            A11yNode front = window(grid);
            front.focused = true;
            int previous = 0;
            for (int limit = whole(front, back); limit > 0; limit--) {
                A11yTree.Snapshot tree = A11yTree.build(List.of(front, back), new A11yIds(), false);
                int all = tree.nodes().size();
                A11yJson.Encoded encoded = A11yJson.encode(tree, limit);
                A11yTree.Snapshot kept = encoded.snapshot();
                List<Integer> ids = idsOf(kept);
                if (!ids.isEmpty()) {
                    check(Wire.frame(A11yJson.snapshot(Long.MAX_VALUE, encoded.body())).length
                            <= Integer.BYTES + limit);
                }
                equal(ids.size() < all, kept.truncated());
                equal(kept.truncated(), encoded.body().contains("\"truncated\":true"));
                check(previous == 0 || ids.size() == previous || ids.size() == previous - 1);
                previous = ids.size();
                // Nothing names a node that was left out.
                check(kept.focus() == null || ids.contains(kept.focus()));
                equal(ids.contains(5), kept.focus() != null);
                for (A11yTree.Item item : kept.roots()) {
                    check(ids.contains(item.id));
                }
                for (A11yTree.Item item : kept.nodes()) {
                    check(item.children.stream().allMatch(child -> ids.contains(child.id)));
                    for (int id : new int[] {item.labeledBy, item.rowHeader, item.columnHeader}) {
                        check(id == A11yNode.UNKNOWN || ids.contains(id));
                    }
                }
            }
            equal(0, previous);
        });
        test("limit: omit a typing hint before cutting nodes", () -> {
            A11yNode field = text(2, "Read Terms 😀");
            field.editable = field.focused = true;
            field.addLink(5, 10, () -> true);
            A11yNode front = window(text(1, "語😀\ud800 \"previousField\":13"), field,
                    text(3, "last"));
            front.focused = true;
            A11yTree.Snapshot tree = A11yTree.build(List.of(front), new A11yIds(), false);
            int limit = whole(front);
            A11yJson.Encoded plain = A11yJson.encode(tree, limit);
            A11yJson.Encoded hint = A11yJson.encode(tree, limit + 64, null, 13);
            check(hint.data().hasPreviousField());
            equal(plain.body(), hint.body().replace(",\"previousField\":13", ""));
            check(Arrays.equals(plain.data().digest(), hint.data().digest()));
            java.io.ByteArrayOutputStream wire = new java.io.ByteArrayOutputStream();
            hint.data().write(wire, 91);
            check(Arrays.equals(wire.toByteArray(), Wire.frame(A11yJson.snapshot(91, hint.body()))));

            A11yJson.Encoded tight = A11yJson.encode(tree, limit, null, 13);
            check(tight.snapshot() == tree && !tight.data().hasPreviousField());
            equal(plain.body(), tight.body());
            A11yJson.Encoded cut = A11yJson.encode(tree, limit - 30, null, 13);
            check(cut.snapshot().truncated() && cut.snapshot().focus() != null);
            check(!cut.data().hasPreviousField());
        });
        test("limit: the largest text and actions fit the Mac's frame", () -> {
            // JSON turns each control character into six bytes.
            A11yNode[] nodes = new A11yNode[A11yTree.MAX_NODES - 1];
            for (int i = 0; i < nodes.length; i++) {
                A11yNode node = nodes[i] = text(i + 1, "\u0001".repeat(i % 2 == 0 ? 60 : 120));
                fill(node);
            }
            A11yTree.Snapshot tree = build(nodes);
            equal(A11yTree.MAX_NODES, tree.nodes().size());
            A11yJson.Encoded encoded = A11yJson.encode(tree, GuestLimits.REPLY_BYTES);
            check(encoded.snapshot() == tree);
            java.io.ByteArrayOutputStream wire = new java.io.ByteArrayOutputStream();
            encoded.data().write(wire, 91);
            check(Arrays.equals(wire.toByteArray(), Wire.frame(A11yJson.snapshot(91, encoded.body()))));
        });
        test("limit: stop at the size measured on Android", () -> {
            equal(2_500, A11yTree.MAX_NODES);
            equal(101, A11yTree.MAX_DEPTH);
            equal(16_384, A11yTree.MAX_STRING_BYTES);
            equal(1_048_576, A11yTree.MAX_TEXT_BYTES);
        });
        test("limit: a long string ends on a whole character", () -> {
            // Four bytes each, after one byte that puts the limit inside a character.
            String value = "a" + "😀".repeat(4096);
            A11yTree.Snapshot tree = build(text(1, value));
            equal(1 + 2 * 4095, tree.nodes().get(1).value.length());
            check(tree.truncated());
            check(!build(text(1, "😀".repeat(4096))).truncated());
        });

        test("limit: only the node with shortened text reports truncation", () -> {
            String exact = "😀".repeat(A11yTree.MAX_STRING_BYTES / 4);
            A11yNode field = text(1, exact + "!");
            field.editable = true;
            A11yNode button = view(2);
            button.className = "android.widget.Button";
            button.description = exact + "!";
            A11yTree.Snapshot tree = build(field, button, text(3, exact));
            check(tree.truncated());
            String body = A11yJson.body(tree);
            equal(3, body.split("\"truncated\":true", -1).length - 1);
            equal(exact, tree.nodes().get(1).value);
            equal(exact, tree.nodes().get(2).label);
            check(!body.substring(body.indexOf("\"id\":4")).contains("truncated"));
            field.password = true;
            field.text = "code";
            field.description = exact + "!";
            check(!A11yJson.body(build(field)).contains("\"truncated\":true"));
        });
        test("password: only bullets leave, however the field is marked", () -> {
            List<Consumer<A11yNode>> marks = List.of(n -> n.password = true,
                    n -> n.inputType = 0x81, n -> n.inputType = 0x91, n -> n.inputType = 0xe1,
                    n -> n.inputType = 0x12,
                    // Flags such as "no suggestions" sit above the variation.
                    n -> n.inputType = 0x80091);
            for (Consumer<A11yNode> mark : marks) {
                A11yNode field = text(1, "hunt");
                field.editable = true;
                field.multiLine = true;
                mark.accept(field);
                // Apps can repeat the text in other places, or in a virtual child.
                field.description = "Entered hunt";
                field.state = "Ends in nt";
                field.tooltip = "hunt";
                field.error = "hunt";
                field.addLink(0, 3, () -> { throw new AssertionError(); });
                field.hint = "Starts with hu";
                field.customActions.add(new A11yNode.CustomAction(0x7f000001, "Show hunt"));
                field.actions.addAll(List.of("focus", "click", "setText", "setSelection"));
                field.selectionStart = 1;
                field.selectionEnd = 4;
                field.live = 2;
                field.children.add(text(2, "hunt"));
                A11yTree.Snapshot tree = build(field);
                String body = A11yJson.body(tree);
                check(!body.contains("hunt"));
                check(!body.contains("\"label\"") && !body.contains("\"hint\""));
                check(!body.contains("\"state\"") && !body.contains("\"help\""));
                check(body.contains("\"actions\":[\"focus\",\"click\","
                        + "\"setText\",\"setSelection\"]"));
                check(body.contains("\"selection\":[1,4]"));
                check(body.contains("\"role\":\"textField\""));
                check(body.contains("\"value\":\"" + BULLETS + "\""));
                check(body.contains("\"password\":true"));
            }
        });
        test("Compose: an accepted password stays masked across a quick focus change", () -> {
            for (boolean animated : List.of(false, true)) {
                for (boolean cut : List.of(false, true)) {
                    A11yIds ids = new A11yIds();
                    A11ySchedule schedule = new A11ySchedule(0);
                    A11yEditor.start(7, 0x8081);
                    for (int now : new int[] {0, 300, 400, 500, 1000}) {
                        if (now == 300 && !animated) {
                            continue;
                        }
                        if (now == 500) {
                            A11yEditor.start(7, 0x8001);
                            schedule.editorChanged(now);
                        }
                        schedule.changed(now);
                        A11yNode password = text(3, "LabOnly729");
                        password.description = password.error = "LabOnly729";
                        password.children.add(text(6, "LabOnly729"));
                        A11yNode ordinary = text(5, "email");
                        password.compose = ordinary.compose = true;
                        password.editable = ordinary.editable = true;
                        password.focused = now < 400;
                        ordinary.focused = !password.focused;
                        A11yNode root = window(password, ordinary);
                        root.focused = true;
                        A11yRead read = schedule.begin(7, now);
                        A11ySchedule.Work work = schedule.take(now);
                        String body = A11yJson.body(read.build(List.of(root), ids, cut));
                        check(read.accept(schedule, work, ids, now));
                        check(!body.contains("LabOnly729") && password.isSecret());
                        if (now >= 500) {
                            check(body.contains("email") && !ids.isSecret(ordinary));
                        }
                        schedule.finished(now, 0);
                    }
                    A11yEditor.current().finish();
                }
            }
        });
        test("Compose: rejected and ambiguous reads do not mark ordinary fields", () -> {
            for (boolean ambiguous : List.of(false, true)) {
                A11yIds ids = new A11yIds();
                A11ySchedule schedule = new A11ySchedule(0);
                A11yEditor.start(7, 0x8081);
                A11yRead read = schedule.begin(7, 0);
                A11yNode a = text(1, "a");
                A11yNode b = text(2, "b");
                a.compose = b.compose = a.editable = b.editable = a.focused = true;
                b.focused = ambiguous;
                A11yNode root = window(a, b);
                root.focused = true;
                read.build(List.of(root), ids, false);
                if (!ambiguous) {
                    A11yEditor.start(7, 0x8001);
                }
                equal(ambiguous, read.accept(schedule, schedule.take(0), ids, 0));
                check(!ids.isSecret(view(1)) && !ids.isSecret(view(2)));
                A11yEditor.current().finish();
            }
        });
        test("keyboard: untyped custom and web fields survive an early focus change", () -> {
            for (int type : new int[] {0x81, 0xe1, 0x91}) {
                A11yEditor.start(7, type);
                A11yIds ids = new A11yIds();
                A11ySchedule schedule = new A11ySchedule(0);
                A11yNode field = text(1, "secret");
                field.editable = field.focused = true;
                if (type != 0x81) {
                    field.webRole = "textField";
                }
                A11yNode root = window(field);
                root.focused = true;
                A11yRead read = schedule.begin(7, 0);
                check(!A11yJson.body(read.build(List.of(root), ids, true)).contains("secret"));
                check(read.accept(schedule, schedule.take(0), ids, 0));
                A11yEditor.current().finish();
                A11yNode revealed = text(1, "secret");
                check(!A11yJson.body(A11yTree.build(List.of(window(revealed)), ids, false))
                        .contains("secret"));
            }
        });
        test("keyboard: fields reporting an ordinary type wait for agreement", () -> {
            for (int type : new int[] {0x81, 0x800e1, 0x12, 0x80091}) {
                A11yIds ids = new A11yIds();
                A11ySchedule schedule = new A11ySchedule(0);
                A11yEditor.start(7, type);
                for (int now : new int[] {0, 500}) {
                    A11ySchedule.Work work = schedule.take(now);
                    equal(now == 0 ? A11ySchedule.Work.READ : A11ySchedule.Work.REREAD, work);
                    A11yRead read = new A11yRead(7);
                    A11yNode web = text(1, "page");
                    web.className = "android.webkit.WebView";
                    web.focused = true;
                    A11yNode field = text(2, "hunt");
                    field.inputType = 1;
                    field.focused = field.editable = true;
                    field.webRole = "textField";
                    field.error = field.description = "hunt";
                    field.children.add(text(3, "hunt"));
                    web.children.add(field);
                    A11yNode email = text(5, "email");
                    email.editable = true;
                    email.webRole = "textField";
                    web.children.add(email);
                    A11yNode front = window(web, text(4, "Continue"));
                    front.focused = true;
                    A11yNode back = new A11yNode(new A11yNode.Key(2, A11yNode.WINDOW), null);
                    A11yNode other = new A11yNode(new A11yNode.Key(2, 2), null);
                    other.focused = other.editable = true;
                    other.text = "notes";
                    back.children.add(other);
                    A11yEditor.start(7, type); // A same-state restart while reading.
                    String body = A11yJson.body(read.build(List.of(front, back), ids, false));
                    check(!body.contains("hunt") && body.contains(BULLETS));
                    check(body.contains("notes") && body.contains("Continue") && !web.isSecret());
                    check(body.contains("email") && !email.isSecret() && !ids.isSecret(view(5)));
                    check(read.accept(schedule, work, ids, now));
                    equal(now != 0, ids.isSecret(view(2)));
                }
                A11yEditor.current().finish();
            }
        });
        test("keyboard: changes during reading or encoding discard the match", () -> {
            A11yIds ids = new A11yIds();
            A11ySchedule schedule = new A11ySchedule(0);
            A11yNode field = text(1, "email");
            field.inputType = 1;
            field.focused = field.editable = true;
            A11yNode root = window(field);
            root.focused = true;
            A11yEditor old = A11yEditor.start(7, 0xe1);
            A11yRead read = new A11yRead(7);
            A11yRead other = new A11yRead(8);
            A11yEditor.start(7, 1);
            check(!old.finish() && other.current());
            check(read.build(List.of(root), ids, false) == null && !field.isSecret());
            check(!read.accept(schedule, A11ySchedule.Work.READ, ids, 0));
            A11yEditor.start(7, 0x81);
            read = new A11yRead(7);
            check(read.build(List.of(root), ids, false) != null);
            check(read.accept(schedule, schedule.take(0), ids, 0));
            read = new A11yRead(7);
            A11ySchedule.Work work = schedule.take(500);
            check(read.build(List.of(root), ids, false) != null);
            A11yEditor.start(8, 0x81);
            check(!read.accept(schedule, work, ids, 500));
            check(!ids.isSecret(view(1)));
            A11yEditor.current().finish();
        });
        test("keyboard: a single rejection after idle leaves the next field readable", () -> {
            A11yIds ids = new A11yIds();
            A11ySchedule schedule = new A11ySchedule(0);
            A11yEditor.start(7, 0x81);
            A11yRead read = schedule.begin(7, 4500);
            A11yEditor.start(7, 1);
            check(!read.accept(schedule, A11ySchedule.Work.READ, ids, 4500));
            A11yNode email = text(2, "email");
            email.editable = email.focused = true;
            A11yRead retry = schedule.begin(7, 4600);
            String body = A11yJson.body(retry.build(List.of(window(email)), ids, false));
            check(body.contains("email") && !email.isSecret());
            check(retry.accept(schedule, A11ySchedule.Work.READ, ids, 4600));
            A11yEditor.current().finish();
        });
        test("keyboard: a changing editor cannot starve other controls", () -> {
            A11yIds ids = new A11yIds();
            A11ySchedule schedule = new A11ySchedule(0);
            int accepted = 0;
            for (int now = 100; now <= 5000; now += 100) {
                A11ySchedule.Work work = schedule.take(now);
                check(work != A11ySchedule.Work.NONE);
                A11yRead read = schedule.begin(7, now);
                A11yEditor.start(7, now % 200 == 0 ? 1 : 0x81);
                A11yNode field = text(1, "secret");
                field.editable = true;
                A11yTree.Snapshot snapshot = read.build(
                        List.of(window(field, text(2, "Continue"))), ids, false);
                if (snapshot == null) {
                    schedule.rejected(now);
                } else {
                    check(read.accept(schedule, work, ids, now));
                    String body = A11yJson.body(snapshot);
                    check(!body.contains("secret") && body.contains("Continue"));
                    check(!ids.isSecret(view(1)));
                    equal((accepted + 1) * 1100, now);
                    accepted++;
                }
                schedule.finished(now, 0);
            }
            equal(4, accepted);
            A11yEditor.current().finish();
            check(schedule.begin(7, 5100).current());
        });
        test("keyboard: uncertain fields are masked once and controls stay readable", () -> {
            for (String focus : List.of("page", "button", "both", "no window", "unknown display")) {
                A11yIds ids = new A11yIds();
                A11ySchedule schedule = new A11ySchedule(0);
                A11yEditor.start(focus.equals("unknown display") ? -1 : 7, 0xe1);
                for (int now : new int[] {0, 500}) {
                    A11yNode a = text(1, "secret");
                    A11yNode b = text(2, "secret");
                    a.editable = b.editable = true;
                    a.focused = !focus.equals("page") && !focus.equals("button");
                    b.focused = focus.equals("both");
                    A11yNode button = text(3, "Sign in");
                    button.className = "android.widget.Button";
                    button.focused = focus.equals("button");
                    A11yNode page = text(4, "page");
                    page.className = "android.webkit.WebView";
                    page.focused = focus.equals("page");
                    page.children.addAll(List.of(a, b, button));
                    A11yNode root = window(page);
                    root.focused = !focus.equals("no window");
                    A11yRead read = new A11yRead(7);
                    String body = A11yJson.body(read.build(List.of(root), ids, false));
                    check(!body.contains("secret") && body.contains("Sign in") && body.contains("page"));
                    check(read.accept(schedule, schedule.take(now), ids, now));
                    for (int id = 1; id <= 4; id++) {
                        check(!ids.isSecret(view(id)));
                    }
                }
                A11yEditor.current().finish();
            }
        });
        test("keyboard: focus moving before a reread starts a new wait", () -> {
            A11yIds ids = new A11yIds();
            A11ySchedule schedule = new A11ySchedule(0);
            A11yEditor.start(7, 0x81);
            for (int now : new int[] {0, 500, 1000}) {
                A11yNode field = text(now == 0 ? 1 : 2, "secret");
                field.inputType = 1;
                field.editable = field.focused = true;
                A11yNode root = window(field);
                root.focused = true;
                A11yRead read = new A11yRead(7);
                A11ySchedule.Work work = schedule.take(now);
                read.build(List.of(root), ids, false);
                if (now == 1000) {
                    schedule.changed(now); // An event during the settled read.
                }
                check(read.accept(schedule, work, ids, now));
                check(!ids.isSecret(view(1)));
                equal(now == 1000, ids.isSecret(view(2)));
            }
            A11yEditor.current().finish();
        });
        test("keyboard: animation cannot postpone an agreeing read", () -> {
            A11yIds ids = new A11yIds();
            A11ySchedule schedule = new A11ySchedule(0);
            A11yEditor.start(7, 0x81);
            for (int now = 0; now <= 30_000; now += 100) {
                if (now % 300 == 0) {
                    schedule.changed(now);
                }
                A11ySchedule.Work work = schedule.take(now);
                if (work == A11ySchedule.Work.NONE) {
                    continue;
                }
                A11yNode field = text(1, "private");
                field.inputType = 1;
                field.editable = field.focused = true;
                A11yNode root = window(field);
                root.focused = true;
                A11yRead read = new A11yRead(7);
                read.build(List.of(root), ids, false);
                check(read.accept(schedule, work, ids, now));
                equal(now >= 500, ids.isSecret(view(1)));
                schedule.finished(now, 0);
            }
            A11yEditor.current().finish();
            check(!A11yJson.body(A11yTree.build(
                    List.of(window(text(1, "private"))), ids, false)).contains("private"));
        });
        test("keyboard: a focused page masks web inputs only until input focus arrives", () -> {
            A11yEditor.start(7, 0x91);
            A11yIds ids = new A11yIds();
            A11yNode a = text(2, "secret");
            A11yNode b = text(3, "secret");
            a.webRole = b.webRole = "textField";
            a.editable = b.editable = true;
            A11yNode page = text(1, "page");
            page.focused = true;
            page.webRole = "rootWebArea";
            page.children.addAll(List.of(a, b));
            A11yNode nativeField = text(4, "native");
            nativeField.editable = true;
            A11yNode root = window(page, nativeField);
            root.focused = true;
            A11yRead read = new A11yRead(7);
            String body = A11yJson.body(read.build(List.of(root), ids, false));
            check(!body.contains("secret") && body.contains("page") && body.contains("native"));
            check(!ids.isSecret(view(2)) && !ids.isSecret(view(3)));
            A11yEditor.current().finish();
        });
        test("keyboard: visible password requires a focused web input", () -> {
            A11yEditor.start(1, 0x80091);
            A11yNode nativeField = text(1, "search");
            nativeField.focused = nativeField.editable = true;
            A11yNode web = text(2, "other");
            web.editable = true;
            web.webRole = "textField";
            A11yNode root = window(nativeField, web);
            root.focused = true;
            new A11yRead(1).build(List.of(root), new A11yIds(), false);
            check(!nativeField.isSecret() && !web.isSecret());
            A11yEditor.current().finish();
        });
        test("password: a revealed password in a plain role is hidden too", () -> {
            A11yNode button = view(1);
            button.className = "android.widget.Button";
            button.text = "hunt";
            button.password = true;
            check(!A11yJson.body(build(button)).contains("hunt"));
        });
        test("password: a field stays one after an app reveals it without a trace", () -> {
            A11yIds ids = A11yIds.forSession();
            A11yNode masked = text(1, BULLETS);
            masked.password = true;
            A11yTree.build(List.of(window(masked)), ids, false);
            // Compose clears the flag and has no input type. The text is then in the clear.
            A11yNode revealed = text(1, "hunter2");
            revealed.editable = true;
            revealed.title = "Ends in er2";
            revealed.customActions.add(new A11yNode.CustomAction(0x7f000001, "Copy hunter2"));
            revealed.children.add(text(2, "hunter2"));
            String body = A11yJson.body(A11yTree.build(List.of(window(revealed)), ids, false));
            check(!body.contains("hunter2"));
            check(!body.contains("\"label\""));
            check(body.contains("\"value\":\"•••••••\""));
            check(body.contains("\"password\":true"));
            // A reconnect gets fresh node numbers but remembers the secret field.
            A11yIds next = A11yIds.forSession();
            revealed.password = false;  // A fresh snapshot has no password flag.
            String again = A11yJson.body(A11yTree.build(List.of(window(revealed)), next, false));
            check(!again.contains("hunter2") && again.contains("\"password\":true"));
            // Another field and a field first seen revealed are still ordinary text.
            check(A11yJson.body(A11yTree.build(List.of(window(text(3, "plain"))), ids, false))
                    .contains("plain"));
            check(A11yJson.body(build(text(1, "hunter2"))).contains("hunter2"));
        });
        test("password: neither source of an empty field's hint leaves Android", () -> {
            A11yNode field = text(1, "Last entry hunt");
            field.editable = field.showingHint = true;
            equal(field.text, only(field).hint);
            field.password = true;
            for (String hint : new String[] {null, "Previous hunt"}) {
                field.hint = hint;
                A11yTree.Item item = only(field);
                equal(null, item.hint);
                equal(null, item.value);
                check(!A11yJson.body(build(field)).contains("hunt"));
            }
        });
        test("password: discarded metadata leaves room for the next control", () -> {
            A11yNode field = text(1, "a😀b");
            field.password = true;
            field.description = "x".repeat(A11yTree.MAX_STRING_BYTES + 1);
            field.customActions.add(new A11yNode.CustomAction(0x7f000001, field.description));
            A11yNode button = text(2, "Continue");
            button.className = "android.widget.Button";
            button.customActions.add(new A11yNode.CustomAction(0x7f000002, "Save"));
            A11yTree.Snapshot tree = build(field, button);
            check(!tree.truncated());
            equal(BULLETS, tree.nodes().get(1).value);
            equal("Continue", tree.nodes().get(2).label);
            equal(button.customActions, tree.nodes().get(2).customActions);
        });
        test("field: other input types are not passwords", () -> {
            for (int type : new int[] {0, 0x1, 0x21, 0x2, 0x3, 0x20001}) {
                A11yNode field = text(1, "plain");
                field.editable = true;
                field.inputType = type;
                equal("plain", only(field).value);
            }
        });

        test("text: controls use it as a label and text nodes as a value", () -> {
            A11yNode button = text(1, "Send");
            button.className = "android.widget.Button";
            equal("Send", only(button).label);
            equal(null, only(button).value);
            button.description = "Send message";
            equal("Send message", only(button).label);
            A11yNode label = text(2, "Total");
            label.description = "Total price";
            equal("Total price", only(label).label);
            equal("Total", only(label).value);
        });
        test("field: error precedes the tooltip and a related label is a fallback", () -> {
            A11yNode field = text(1, "123");
            field.editable = true;
            field.error = "Too short";
            field.tooltip = "Enter four digits";
            A11yNode label = text(2, "Code");
            field.labeledBy = label.key;
            A11yTree.Item item = build(field, label).nodes().get(1);
            equal("Code", item.label);
            equal("123", item.value);
            equal("Too short. Enter four digits", item.help);
            label.description = "Postal code";
            equal("Postal code", build(field, label).nodes().get(1).label);
            field.description = "ZIP";
            field.tooltip = field.error;
            item = build(field, label).nodes().get(1);
            equal("ZIP", item.label);
            equal("Too short", item.help);
        });
        test("field: an editor cannot supply a label or a label reference", () -> {
            for (boolean multiline : List.of(false, true)) {
                A11yNode source = text(1, "Typed text");
                source.editable = true;
                source.multiLine = multiline;
                A11yNode field = text(2, "123");
                field.editable = true;
                field.labeledBy = source.key;
                A11yTree.Snapshot tree = build(field, source);
                equal(null, tree.nodes().get(1).label);
                equal("Typed text", tree.nodes().get(2).value);
                check(!A11yJson.body(tree).contains("labeledBy"));
                source.description = "Source";
                equal(null, build(field, source).nodes().get(1).label);
                field.description = "Postal code";
                equal("Postal code", build(field, source).nodes().get(1).label);
            }
        });
        test("field: password labels and their descendants cannot label other fields", () -> {
            A11yNode secret = text(1, "hunt");
            secret.password = true;
            secret.error = "hunt";
            secret.children.add(text(2, "hunt"));
            A11yNode field = view(3);
            field.editable = true;
            for (A11yNode source : List.of(secret, secret.children.get(0))) {
                field.labeledBy = source.key;
                A11yTree.Snapshot snapshot = build(field, secret);
                equal(null, snapshot.nodes().get(1).label);
                check(!A11yJson.body(snapshot).contains("hunt"));
            }
            field.password = true;
            field.labeledBy = secret.key;
            secret.password = false;
            equal(null, build(field, secret).nodes().get(1).label);
        });
        test("links: Chromium can label a link with a pane title and hide the text", () -> {
            A11yNode node = text(1, "");
            node.webRole = "link";
            node.title = "Terms";
            equal("Terms", only(node).label);
            A11yActions.Target shown = A11yActions.Target.from(node, 1);
            equal(32, shown.paragraph().length);
            equal(0, shown.links());
            check(A11yActions.sameLinks(shown, node));
            node.title = "Privacy";
            check(!A11yActions.sameLinks(shown, node));
            node.description = "Read";
            node.text = "x".repeat(A11yTree.MAX_STRING_BYTES) + "a";
            shown = A11yActions.Target.from(node, 1);
            node.text += "b";
            check(!A11yActions.sameLinks(shown, node));
            shown = A11yActions.Target.from(node, 1);
            node.addLink(0, 5, () -> true);
            check(!A11yActions.sameLinks(shown, node));
        });
        test("links: a Chromium role cannot turn a plain or masked field into a link", () -> {
            A11yNode node = text(1, "draft");
            node.webRole = "link";
            A11yActions.Target link = A11yActions.Target.from(node, 1);
            node.editable = true;
            equal("textField", only(node).role);
            check(!A11yActions.sameLinks(link, node));
            A11yActions.Target field = A11yActions.Target.from(node, 1);
            equal(null, field.paragraph());
            node.text += "s";
            equal(field, A11yActions.Target.from(node, 1));
            check(A11yActions.sameLinks(field, node));
            node.editable = false;
            node.text = "draft";
            node.editorMasked = true;
            equal(null, A11yActions.Target.from(node, 1).paragraph());
            check(!A11yActions.sameLinks(link, node));
        });
        test("links: compare the whole paragraph without keeping it", () -> {
            String tail = "x".repeat(200_000);
            A11yNode node = text(1, "Terms" + tail);
            node.addLink(0, 5, () -> true);
            equal(16_384, only(node).value.length());
            A11yActions.Target shown = A11yActions.Target.from(node, 1);
            equal(32, shown.paragraph().length);
            equal(shown, A11yActions.Target.from(node, 1));
            check(A11yActions.clickLink(shown, node, 1));
            node.text += "y";
            check(!A11yActions.clickLink(shown, node, 1));
            node.text = "Terms" + tail + (char) 0xd800;
            A11yActions.Target isolated = A11yActions.Target.from(node, 1);
            node.text = "Terms" + tail + (char) 0xd801;
            check(!A11yActions.clickLink(isolated, node, 1));
            node.text = "Terms" + tail;
            node.links.clear();
            node.addLink(1, 5, () -> true);
            check(!shown.equals(A11yActions.Target.from(node, 1)));
            check(!A11yActions.clickLink(shown, node, 1));
        });
        test("links: the same words cannot activate a replacement span or URL", () -> {
            A11yNode node = text(1, "Read Terms");
            node.addLink(5, 10, 7, "one", () -> true);
            only(node);
            A11yActions.Target target = A11yActions.Target.from(node, 1);
            check(A11yActions.clickLink(target, node, 1));
            node.links.clear();
            node.addLink(5, 10, 8, "one", () -> { throw new AssertionError(); });
            check(!A11yActions.clickLink(target, node, 1));
            node.links.clear();
            node.addLink(5, 10, 7, "two", () -> { throw new AssertionError(); });
            check(!A11yActions.clickLink(target, node, 1));
        });
        test("links: two actions keep the paragraph and the app's own action", () -> {
            A11yNode node = text(1, "Read one or two");
            List<String> clicked = new ArrayList<>();
            node.addLink(5, 8, () -> { throw new AssertionError("stale click"); });
            node.addLink(12, 15, () -> { throw new AssertionError("stale click"); });
            node.addLink(-1, 4, () -> { throw new AssertionError(); });
            node.addLink(4, 4, () -> { throw new AssertionError(); });
            node.addLink(7, 17, () -> { throw new AssertionError(); });
            A11yNode.CustomAction copy = new A11yNode.CustomAction(0x7f000001, "Copy");
            node.customActions.add(copy);
            A11yTree.Item item = only(node);
            equal("text", item.role);
            equal(node.text, item.value);
            equal(List.of(copy, new A11yNode.CustomAction(1, "one"),
                    new A11yNode.CustomAction(2, "two")), item.customActions);
            A11yNode current = text(1, node.text);
            current.addLink(5, 8, () -> {
                clicked.add("first");
                return false;
            });
            current.addLink(12, 15, () -> clicked.add("second"));
            A11yActions.Target target = A11yActions.Target.from(node, 1);
            node.links.clear(); // The target must not need the original callbacks.
            check(A11yActions.clickLink(target, current, 2));
            check(!A11yActions.clickLink(target, current, 1));
            current.visible = false;
            check(!A11yActions.clickLink(target, current, 1));
            current.visible = true;
            check(!A11yActions.clickLink(target, current, 3));
            check(!A11yActions.clickLink(target, current, 0x100000001L));
            current.password = true;
            check(!A11yActions.clickLink(target, current, 1));
            current.password = false;
            current.text = "Read xxx or two";
            check(!A11yActions.clickLink(target, current, 1));
            current.text = node.text;
            current.links.remove(0);
            check(!A11yActions.clickLink(target, current, 1));
            node.password = true;
            check(only(node).customActions.isEmpty());
            check(!A11yActions.clickLink(A11yActions.Target.from(node, 1), current, 1));
            equal(List.of("second", "first"), clicked);
        });
        test("metadata: preserve the label relation even when the field has a name", () -> {
            A11yNode label = text(2, "Number");
            A11yNode field = text(1, "123");
            field.editable = true;
            field.description = "Code";
            field.labeledBy = label.key;
            field.error = "Too short";
            field.tooltip = "Enter four digits";
            A11yTree.Snapshot tree = build(field, label);
            String body = A11yJson.body(tree);
            check(body.contains("\"labeledBy\":" + tree.nodes().get(2).id));
            check(body.contains("\"error\":\"Too short\""));
            check(body.contains("\"help\":\"Too short. Enter four digits\""));
            equal("Code", tree.nodes().get(1).label);
            check(!A11yJson.body(build(field)).contains("labeledBy"));
            label.visible = false;
            check(!A11yJson.body(build(field, label)).contains("labeledBy"));
            label.visible = true;
            label.password = true;
            check(!A11yJson.body(build(field, label)).contains("labeledBy"));
            for (A11yNode.Key key : List.of(new A11yNode.Key(2, 2), new A11yNode.Key(1, 2, 2))) {
                A11yNode other = new A11yNode(key, null);
                other.text = "Other";
                field.labeledBy = key;
                field.description = null;
                tree = build(field, other);
                equal(null, tree.nodes().get(1).label);
                check(!A11yJson.body(tree).contains("labeledBy"));
            }
        });
        test("metadata: omit ranges outside the transmitted UTF-16 value but keep actions", () -> {
            A11yNode node = text(1, "😀 " + "x".repeat(16383));
            node.addLink(16384, 16386, () -> true);
            node.addLink(3, 5, () -> true);
            node.addLink(16382, 16384, () -> true);
            String body = A11yJson.body(build(node));
            check(body.contains("\"links\":[{\"start\":3,\"end\":5,\"action\":2}]"));
            equal(3, node.offeredLinks);
            node.editable = node.showingHint = true;
            check(!A11yJson.body(build(node)).contains("\"links\""));
        });
        test("links: a link near the start of a long text is sent with its range", () -> {
            String start = "Read the Terms first. ";
            for (int length : new int[] {9_000, A11yTree.MAX_STRING_BYTES, 20_000}) {
                A11yNode node = text(1, start + "x".repeat(length - start.length()));
                node.addLink(9, 14, () -> true);
                String body = A11yJson.body(build(node));
                check(body.contains("\"links\":[{\"start\":9,\"end\":14,\"action\":1}]"));
                check(body.contains("{\"id\":1,\"label\":\"Terms\"}"));
                equal(length > A11yTree.MAX_STRING_BYTES, body.contains("\"truncated\":true"));
            }
        });
        test("links: omit either split surrogate boundary without changing action IDs", () -> {
            A11yNode node = text(1, "a😀b");
            node.addLink(2, 4, () -> true);
            node.addLink(0, 2, () -> true);
            node.addLink(1, 3, () -> true);
            A11yTree.Snapshot tree = build(node);
            check(A11yJson.body(tree).contains("\"links\":[{\"start\":1,\"end\":3,\"action\":3}]"));
            equal(3, tree.nodes().get(1).customActions.size());
            for (int id = 1; id <= 3; id++) {
                check(A11yActions.clickLink(A11yActions.Target.from(node, 1), node, id));
            }
        });
        test("metadata: limit Compose descriptions and errors and mask every new field", () -> {
            A11yNode node = text(1, "secret");
            node.compose = node.checkable = true;
            node.roleDescription = "Schalter";
            String body = A11yJson.body(build(node));
            check(body.contains("\"role\":\"switch\"") && body.contains("\"roleDescription\":\"Schalter\""));
            node.compose = false;
            check(!A11yJson.body(build(node)).contains("roleDescription"));
            node.compose = true;
            node.error = node.roleDescription = "😀".repeat(4097);
            body = A11yJson.body(build(node));
            check(body.contains("\"error\":\"" + "😀".repeat(4096) + "\""));
            check(body.contains("\"roleDescription\":\"" + "😀".repeat(4096) + "\""));
            check(body.contains("\"truncated\":true"));
            node.error = node.roleDescription = node.text;
            node.addLink(0, 2, () -> true);
            A11yNode label = text(2, "Label");
            node.labeledBy = label.key;
            node.password = true;
            body = A11yJson.body(build(node, label));
            check(body.contains("••••••"));
            for (String omitted : List.of("secret", "roleDescription", "labeledBy", "links", "error")) {
                check(!body.contains(omitted));
            }
        });
        test("metadata: new text uses only the remaining snapshot budget", () -> {
            A11yNode[] nodes = new A11yNode[A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES];
            for (int i = 0; i < nodes.length; i++) {
                nodes[i] = text(i + 1, "x".repeat(A11yTree.MAX_STRING_BYTES));
                nodes[i].compose = true;
                nodes[i].roleDescription = "Onglet";
            }
            A11yTree.Snapshot snapshot = build(nodes);
            equal(nodes.length + 1, snapshot.nodes().size());
            check(snapshot.truncated() && snapshot.nodes().get(1).truncated);
            check(!A11yJson.body(snapshot).contains("roleDescription"));
        });
        test("links: a whole link keeps its role without a duplicate action", () -> {
            A11yNode node = text(1, "Help");
            node.addLink(0, 4, () -> true);
            equal("link", only(node).role);
            check(only(node).customActions.isEmpty());
        });
        test("selection: sorted, and inside the value that is sent", () -> {
            A11yNode field = text(1, "abc");
            field.editable = true;
            field.selectionStart = 9;
            field.selectionEnd = 1;
            equal("1,3", only(field).selection[0] + "," + only(field).selection[1]);
            field.selectionStart = -1;
            check(only(field).selection == null);
        });
        test("focus: the innermost view in the focused window", () -> {
            A11yNode web = view(1);
            web.className = "android.webkit.WebView";
            web.focused = true;
            A11yNode input = text(2, "x");
            input.editable = input.focused = true;
            web.children.add(input);
            A11yNode back = window(web);
            A11yNode front = new A11yNode(new A11yNode.Key(2, A11yNode.WINDOW), null);
            A11yNode other = text(3, "y");
            other.focused = true;
            front.children.add(other);
            equal(null, A11yTree.build(List.of(front, back), new A11yIds(), false).focus());
            back.focused = true;
            A11yTree.Snapshot tree = A11yTree.build(List.of(front, back), new A11yIds(), false);
            equal("x", tree.nodes().get(tree.focus() - 1).value);
        });

        test("actions: sliders step, whichever actions the app offers", () -> {
            A11yNode slider = view(1);
            slider.className = "android.widget.SeekBar";
            slider.range = new A11yNode.Range(0, 100, 0);
            slider.actions.addAll(
                    List.of(A11yActions.SCROLL_FORWARD, A11yActions.SET_PROGRESS));
            equal(List.of("increment"), only(slider).actions);
            slider.actions.remove(A11yActions.SCROLL_FORWARD);
            equal(List.of("increment", "decrement"), only(slider).actions);
            slider.className = "android.widget.ScrollView";
            slider.actions.add(A11yActions.SCROLL_FORWARD);
            equal(List.of("scrollForward"), only(slider).actions);
        });
        test("actions: a step is a twentieth, at least one whole unit, inside the range", () -> {
            equal(5f, A11yActions.step(0, 100, 0, true, true));
            equal(1f, A11yActions.step(0, 5, 0, true, true));
            equal(0.45f, A11yActions.step(0, 1, 0.5f, false, false));
            equal(100f, A11yActions.step(0, 100, 98, true, true));
            equal(0f, A11yActions.step(0, 100, 2, true, false));
        });
        test("actions: refreshed text has to fit in a snapshot", () -> {
            A11yNode field = text(1, "short");
            A11yNode secret = text(2, "short");
            secret.password = true;
            String full = "é".repeat(A11yTree.MAX_STRING_BYTES / 2);
            check(A11yActions.canWrite("new", A11yActions.Target.from(field, 1), full));
            check(!A11yActions.canWrite("new", A11yActions.Target.from(field, 1), full + "x"));
            check(!A11yActions.canWrite("new", A11yActions.Target.from(secret, 1), "x".repeat(A11yTree.MAX_STRING_BYTES + 1)));
            check(A11yActions.canWrite("new", A11yActions.Target.from(field, 1), null));
        });
        test("actions: text that was sent only in part cannot be replaced", () -> {
            A11yNode[] nodes = new A11yNode[A11yTree.MAX_TEXT_BYTES / A11yTree.MAX_STRING_BYTES + 1];
            int last = nodes.length - 1;
            for (int i = 0; i < last; i++) {
                nodes[i] = text(i + 1, "x".repeat(A11yTree.MAX_STRING_BYTES - (i == 0 ? 6 : 0)));
            }
            for (boolean password : new boolean[] {false, true}) {
                // The refreshed text is short, so only the snapshot can tell. Bullets take three
                // bytes each.
                for (String text : List.of(password ? "ab" : "abcdef", password ? "abc" : "abcdefg")) {
                    A11yNode field = nodes[last] = text(last + 1, text);
                    field.editable = true;
                    field.password = password;
                    A11yTree.Snapshot tree = build(nodes);
                    boolean whole = text.length() == (password ? 2 : 6);
                    equal(password ? 2 : 6, tree.nodes().get(last + 1).value.length());
                    equal(!whole, tree.nodes().get(last + 1).truncated);
                    equal(whole, A11yActions.canWrite("new", A11yActions.Target.from(field, 1), field.text));
                }
            }
            // A description takes the space first, so the field looks empty.
            A11yNode field = nodes[last] = text(last + 1, "draft");
            field.editable = true;
            field.description = "Notes!";
            equal(null, build(nodes).nodes().get(last + 1).value);
            check(!A11yActions.canWrite("new", A11yActions.Target.from(field, 1), field.text));
            // Leaving out something else does not stop an edit.
            field.description = null;
            field.hint = "Type here";
            check(build(nodes).nodes().get(last + 1).truncated);
            check(A11yActions.canWrite("new", A11yActions.Target.from(field, 1), field.text));
        });
        test("actions: bullets never go back into a password field", () -> {
            A11yNode field = text(1, "text");
            check(A11yActions.canWrite(BULLETS, A11yActions.Target.from(field, 1), "text"));
            field.password = true;
            check(!A11yActions.canWrite(BULLETS + "x", A11yActions.Target.from(field, 1), null));
            check(A11yActions.canWrite("hunter2", A11yActions.Target.from(field, 1), BULLETS));
        });
        test("actions: only labelled actions from apps are custom", () -> {
            check(A11yActions.isCustom(0x7f0a0001, "Archive"));
            check(A11yActions.isCustom(0x10000000, "Share"));
            check(!A11yActions.isCustom(0x7f0a0001, " "));
            check(!A11yActions.isCustom(0x7f0a0001, null));
            check(!A11yActions.isCustom(0x10, "Open"));
            check(!A11yActions.isCustom(0x01020036, "Show"));
        });

        test("json: a plain node has only the four required fields", () -> {
            A11yNode node = view(1);
            node.className = "android.widget.Button";
            equal("\"roots\":[1],\"focus\":null,\"truncated\":false,\"nodes\":["
                    + "{\"id\":1,\"role\":\"window\",\"bounds\":[0,0,100,200],\"children\":[2]},"
                    + "{\"id\":2,\"role\":\"button\",\"bounds\":[0,0,100,200],\"children\":[]}]",
                    A11yJson.body(build(node)));
        });
        test("landmarks: keep the control role and separate both titles from its label", () -> {
            A11yNode button = text(1, "Details");
            button.className = "android.widget.Button";
            button.heading = true;
            button.title = "Account";
            button.containerTitle = "Preferences";
            String body = A11yJson.body(build(button));
            check(body.contains("\"role\":\"button\"") && body.contains("\"heading\":true"));
            check(body.contains("\"label\":\"Details\""));
            check(body.contains("\"paneTitle\":\"Account\""));
            check(body.contains("\"containerTitle\":\"Preferences\""));
            button.password = true;
            body = A11yJson.body(build(button));
            check(!body.contains("Details") && !body.contains("Account"));
            check(!body.contains("Preferences") && !body.contains("heading"));
        });
        test("landmarks: an empty container keeps its title and a window has no pane", () -> {
            A11yNode container = view(1);
            container.containerTitle = "x".repeat(A11yTree.MAX_STRING_BYTES + 1);
            A11yNode root = window(container);
            root.title = "Android System";
            A11yTree.Snapshot snapshot = A11yTree.build(List.of(root), new A11yIds(), false);
            String body = A11yJson.body(snapshot);
            equal(2, snapshot.nodes().size());
            check(body.contains("Android System") && !body.contains("paneTitle"));
            check(snapshot.nodes().get(1).truncated && snapshot.truncated());
            equal(A11yTree.MAX_STRING_BYTES, snapshot.nodes().get(1).containerTitle.length());
            A11yNode heading = view(2);
            heading.heading = true;
            check(A11yJson.body(build(heading)).contains("\"heading\":true"));
        });
        test("json: every optional field", () -> {
            A11yNode node = text(1, "ab");
            node.editable = node.focused = node.selected = node.checkable = node.item = true;
            node.enabled = false;
            node.description = "d";
            node.hint = "h";
            node.state = "s";
            node.tooltip = "t";
            node.checked = 2;
            node.expanded = 0;
            node.range = new A11yNode.Range(0, 1.5f, -1);
            node.row = 0;
            node.column = 1;
            node.rowSpan = 1;
            node.selectionStart = 1;
            node.selectionEnd = 2;
            node.live = 1;
            node.actions.add("click");
            node.customActions.add(new A11yNode.CustomAction(0x7f000001, "Pin"));
            String body = A11yJson.body(build(node));
            String expected = "{\"id\":2,\"role\":\"textField\",\"bounds\":[0,0,100,200],"
                    + "\"children\":[],\"label\":\"d\",\"value\":\"ab\",\"hint\":\"h\","
                    + "\"state\":\"s\",\"help\":\"t\",\"enabled\":false,\"focused\":true,"
                    + "\"selected\":true,\"checked\":2,\"expanded\":false,"
                    + "\"range\":{\"min\":0.0,\"max\":1.5,\"current\":-1.0},"
                    + "\"row\":0,\"column\":1,\"rowSpan\":1,\"selection\":[1,2],"
                    + "\"live\":\"polite\","
                    + "\"actions\":[\"click\",{\"id\":2130706433,\"label\":\"Pin\"}]}";
            check(body.endsWith(expected + "]"));
        });
        test("json: a grid has counts, and unknown counts are left out", () -> {
            A11yNode grid = view(1);
            grid.collection = true;
            grid.rows = 2;
            grid.columns = 3;
            check(A11yJson.body(build(grid)).contains("\"rows\":2,\"columns\":3"));
            grid.rows = -1;
            check(!A11yJson.body(build(grid)).contains("rows"));
        });
        test("json: a range with an open end is left out", () -> {
            A11yNode node = view(1);
            node.className = "android.widget.SeekBar";
            node.range = new A11yNode.Range(0, Float.POSITIVE_INFINITY, 1);
            check(!A11yJson.body(build(node)).contains("range"));
        });
        test("json: text is escaped and the frame is complete", () -> {
            String body = A11yJson.body(build(text(1, "a\"\\\n\u0001é")));
            check(body.contains("\"value\":\"a\\\"\\\\\\u000a\\u0001é\""));
            check(A11yJson.snapshot(7, body).startsWith(
                    "{\"v\":1,\"ok\":true,\"event\":\"snapshot\",\"seq\":7,\"roots\":[1],"));
            equal("{\"v\":1,\"ok\":true,\"event\":\"ready\"}", A11yJson.event("ready"));
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    static A11yNode view(long id) {
        return at(new A11yNode(new A11yNode.Key(1, id), null), 0, 0, 100, 200);
    }

    static A11yNode text(long id, String text) {
        A11yNode node = view(id);
        node.text = text;
        return node;
    }

    static A11yNode window(A11yNode... views) {
        A11yNode window = view(A11yNode.WINDOW);
        window.children.addAll(List.of(views));
        return window;
    }

    /** Gives a node every field and two custom actions, at their longest. */
    static void fill(A11yNode node) {
        node.editable = node.clickable = node.checkable = node.item = true;
        node.left = node.top = node.right = node.bottom = Integer.MIN_VALUE;
        node.row = node.column = node.rowSpan = node.columnSpan = Integer.MAX_VALUE;
        node.range = new A11yNode.Range(-Float.MAX_VALUE, Float.MAX_VALUE, Float.MIN_VALUE);
        node.actions.addAll(List.of("click", "longClick", "focus", "a11yFocus", "scrollForward",
                "scrollBackward", "scrollUp", "scrollDown", "scrollLeft", "scrollRight", "setText",
                "setSelection", "expand", "collapse", "dismiss"));
        for (int i = 0; i < 2; i++) {
            node.customActions.add(new A11yNode.CustomAction(Integer.MIN_VALUE, "\u0001"));
        }
    }

    static A11yTree.Snapshot build(A11yNode... views) {
        return A11yTree.build(List.of(window(views)), new A11yIds(), false);
    }

    /** The largest reply that these windows can need. */
    private static int whole(A11yNode... windows) {
        String body = A11yJson.body(A11yTree.build(List.of(windows), new A11yIds(), false));
        return Wire.frame(A11yJson.snapshot(Long.MAX_VALUE, body)).length + 10;
    }

    /** The text of a snapshot as its budget counts it. */
    private static int sent(A11yTree.Snapshot tree) {
        int bytes = 0;
        for (A11yTree.Item item : tree.nodes()) {
            for (String text : Arrays.asList(item.label, item.value, item.hint, item.state,
                    item.help, item.error, item.roleDescription, item.paneTitle,
                    item.containerTitle)) {
                bytes += text == null ? 0 : text.getBytes(StandardCharsets.UTF_8).length;
            }
            for (A11yNode.CustomAction action : item.customActions) {
                bytes += 40 + action.label().getBytes(StandardCharsets.UTF_8).length;
            }
        }
        return bytes;
    }

    private static A11yNode table(long id) {
        A11yNode table = view(id);
        table.webRole = "table";
        return table;
    }

    private static A11yNode cell(long id, int row, int column, String role, String value) {
        A11yNode cell = text(id, value);
        cell.webRole = role;
        cell.item = true;
        cell.row = row;
        cell.column = column;
        cell.rowSpan = cell.columnSpan = 1;
        return cell;
    }

    private static A11yNode tab(long id) {
        A11yNode node = text(id, "x");
        node.className = "android.app.ActionBar$Tab";
        return node;
    }

    private static A11yNode at(A11yNode node, int left, int top, int right, int bottom) {
        node.left = left;
        node.top = top;
        node.right = right;
        node.bottom = bottom;
        return node;
    }

    private static String role(Consumer<A11yNode> setup) {
        A11yNode node = view(1);
        setup.accept(node);
        return A11yRole.of(node);
    }

    private static A11yTree.Item only(A11yNode view) {
        return build(view).roots().get(0).children.get(0);
    }

    private static List<String> values(A11yNode... views) {
        return build(views).roots().get(0).children.stream().map(child -> child.value).toList();
    }

    private static List<Integer> idsOf(A11yTree.Snapshot tree) {
        List<Integer> ids = new ArrayList<>();
        tree.nodes().forEach(item -> ids.add(item.id));
        return ids;
    }

    private interface Body {
        void run() throws Exception;
    }

    private static void test(String name, Body body) {
        sRun++;
        try {
            body.run();
            System.out.println("ok   " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL " + name + ": " + t);
        }
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError("line "
                    + new Throwable().getStackTrace()[1].getLineNumber());
        }
    }

    private static void equal(Object expected, Object actual) {
        if (!java.util.Objects.equals(expected, actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
