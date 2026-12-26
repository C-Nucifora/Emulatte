package org.local.emulatte.guest;

import java.util.Map;

/**
 * Picks a protocol role for a node. Has no Android types.
 *
 * <p>The tables and their order follow Chromium's services/accessibility/android, which maps the
 * same data for ChromeOS.
 */
final class A11yRole {
    private static final Map<String, String> CLASSES = Map.ofEntries(
            Map.entry("android.app.ActionBar$Tab", "tab"),
            Map.entry("androidx.appcompat.app.ActionBar$Tab", "tab"),
            Map.entry("android.app.AlertDialog", "dialog"),
            Map.entry("android.app.Dialog", "dialog"),
            Map.entry("android.view.MenuItem", "menuItem"),
            Map.entry("android.webkit.WebView", "web"),
            Map.entry("android.widget.AbsListView", "list"),
            Map.entry("android.widget.Button", "button"),
            Map.entry("android.widget.CheckBox", "checkbox"),
            Map.entry("android.widget.CompoundButton", "checkbox"),
            Map.entry("android.widget.ExpandableListView", "list"),
            Map.entry("android.widget.GridView", "grid"),
            Map.entry("android.widget.HorizontalScrollView", "scroll"),
            Map.entry("android.widget.Image", "image"),
            Map.entry("android.widget.ImageButton", "button"),
            Map.entry("android.widget.ImageView", "image"),
            Map.entry("android.widget.ListView", "list"),
            Map.entry("android.widget.PopupMenu", "menu"),
            Map.entry("android.widget.ProgressBar", "progress"),
            Map.entry("android.widget.RadioButton", "radio"),
            Map.entry("android.widget.RatingBar", "slider"),
            Map.entry("android.widget.ScrollView", "scroll"),
            Map.entry("android.widget.SeekBar", "slider"),
            Map.entry("android.widget.Spinner", "popup"),
            Map.entry("android.widget.Switch", "switch"),
            Map.entry("android.widget.TabWidget", "tabs"),
            Map.entry("android.widget.ToggleButton", "switch"),
            Map.entry("android.widget.Toolbar", "toolbar"),
            Map.entry("androidx.appcompat.widget.Toolbar", "toolbar"),
            Map.entry("androidx.recyclerview.widget.RecyclerView", "list"));

    /** Role names from Chromium's ax_enums.mojom. Unlisted ones fall through to the other rules. */
    private static final Map<String, String> WEB = Map.ofEntries(
            Map.entry("alertDialog", "dialog"),
            Map.entry("button", "button"),
            Map.entry("cell", "cell"),
            Map.entry("checkBox", "checkbox"),
            Map.entry("columnHeader", "cell"),
            Map.entry("comboBoxMenuButton", "popup"),
            Map.entry("comboBoxSelect", "popup"),
            Map.entry("dialog", "dialog"),
            Map.entry("grid", "grid"),
            Map.entry("gridCell", "cell"),
            Map.entry("heading", "heading"),
            Map.entry("image", "image"),
            Map.entry("link", "link"),
            Map.entry("list", "list"),
            Map.entry("listBox", "list"),
            Map.entry("menu", "menu"),
            Map.entry("menuBar", "menu"),
            Map.entry("menuItem", "menuItem"),
            Map.entry("menuItemCheckBox", "menuItem"),
            Map.entry("menuItemRadio", "menuItem"),
            Map.entry("menuListPopup", "menu"),
            Map.entry("meter", "progress"),
            Map.entry("popUpButton", "popup"),
            Map.entry("progressIndicator", "progress"),
            Map.entry("radioButton", "radio"),
            Map.entry("rootWebArea", "web"),
            Map.entry("rowHeader", "cell"),
            Map.entry("scrollView", "scroll"),
            Map.entry("slider", "slider"),
            Map.entry("switch", "switch"),
            Map.entry("tab", "tab"),
            Map.entry("tabList", "tabs"),
            Map.entry("table", "grid"),
            Map.entry("toggleButton", "switch"),
            Map.entry("toolbar", "toolbar"),
            Map.entry("treeGrid", "grid"),
            Map.entry("webView", "web"));

    private A11yRole() {}

    static String of(A11yNode node) {
        if (node.isWindow()) {
            return "window";
        }
        // Some apps use EditText as a container, so the class name alone is not enough.
        if (node.editable || node.isSecret()
                || (node.className.equals("android.widget.EditText") && node.children.isEmpty())) {
            return node.multiLine && !node.isSecret() ? "textArea" : "textField";
        }
        if (node.link) {
            return "link";
        }
        String role = WEB.get(node.webRole);
        if (role == null) {
            role = CLASSES.get(node.className);
        }
        if ("image".equals(role) && node.clickable && node.webRole.isEmpty()) {
            return "button";
        }
        if ("list".equals(role) && node.rows > 1 && node.columns > 1) {
            return "grid";
        }
        if (node.heading && (role == null || role.equals("cell")) && !blank(node)) {
            return "heading";
        }
        return role != null ? role : guess(node);
    }

    /** For plain views, custom views and Compose, which names few classes. */
    private static String guess(A11yNode node) {
        // Compose sets a localised role description for these two roles. Only switches
        // are checkable. Tabs use selected, and unselected tabs offer a click.
        if (node.compose && !node.roleDescription.isBlank()) {
            if (node.checkable) {
                return "switch";
            }
            if (node.selected || node.clickable || node.item) {
                return "tab";
            }
        }
        // Older versions may lack the Compose semantics key.
        if (node.roleDescription.equalsIgnoreCase("switch")) {
            return "switch";
        }
        if (node.roleDescription.equalsIgnoreCase("tab")) {
            return "tab";
        }
        if (node.checkable) {
            return "checkbox";
        }
        if (node.collection) {
            return node.rows > 1 && node.columns > 1 ? "grid" : "list";
        }
        if (node.range != null) {
            return node.actions.contains(A11yActions.SET_PROGRESS) ? "slider" : "progress";
        }
        if (node.scrollable) {
            return "scroll";
        }
        if (node.children.isEmpty() && node.text != null && !node.text.isBlank()) {
            return "text";
        }
        if (node.item) {
            return "cell";
        }
        return node.children.isEmpty() ? "unknown" : "group";
    }

    /** A generic Android heading gives no axis. Keep the existing role for older Macs. */
    static String header(A11yNode node) {
        return switch (node.webRole) {
            case "rowHeader" -> "row";
            case "columnHeader" -> "column";
            default -> null;
        };
    }

    private static boolean blank(A11yNode node) {
        return (node.text == null || node.text.isBlank())
                && (node.description == null || node.description.isBlank());
    }

    /** Roles whose text is a value. Everything else uses its text as a label. */
    static boolean isText(String role) {
        return switch (role) {
            case "text", "heading", "textField", "textArea" -> true;
            default -> false;
        };
    }

    static boolean isField(String role) {
        return role.equals("textField") || role.equals("textArea");
    }
}
