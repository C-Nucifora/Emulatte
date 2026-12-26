package org.local.emulatte.guest;

import android.content.Context;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.Map;

/** Performs one action on a node from a watch's last snapshot. */
final class A11yActor {
    private A11yActor() {}

    static void act(Context context, Displays displays, JSONObject request) throws RequestException {
        long display = RequestHandler.requireInteger(request, "display");
        long id = RequestHandler.requireInteger(request, "node");
        Object action = request.opt("action");
        String grant = RequestHandler.requireString(request, "grant");
        A11yBridge bridge = A11yBridge.require(context, grant);
        if (!GuestApplication.sharingAllowed(context)) {
            throw new RequestException("Unlock Android first.", "locked");
        }
        A11yNode shown = bridge.find(display, id);
        boolean done;
        try {
            // Windows have no actions. A copy leaves the snapshot's own node as it was sent.
            AccessibilityNodeInfo node = shown.handle instanceof AccessibilityNodeInfo info
                    ? new AccessibilityNodeInfo(info) : null;
            if (node != null && (!node.refresh() || !isOn(node, shown, display))) {
                throw A11yBridge.stale();
            }
            // Refresh can wait for an app while the original session closes.
            if (!displays.stillAllowed(display) || A11yBridge.require(context, grant) != bridge
                    || !GuestApplication.sharingAllowed(context)) {
                throw A11yBridge.stale();
            }
            done = node != null && perform(node, shown, action, request);
        } catch (RuntimeException e) {
            // An exception from Android can contain text from an app.
            throw refused();
        }
        if (!done) {
            throw refused();
        }
        if ("click".equals(action) || action instanceof JSONObject) {
            long now = SystemClock.elapsedRealtime();
            for (A11yWatch watch : bridge.watches) {
                if (watch.display == display) {
                    watch.schedule.clicked(now);
                }
            }
        }
    }

    /** An app can move to another display, with its views, before the next snapshot of this one. */
    private static boolean isOn(AccessibilityNodeInfo node, A11yNode shown, long display) {
        AccessibilityWindowInfo window = node.getWindow();
        return window != null && window.getDisplayId() == display
                && shown.key.equals(A11yReader.key(node, window.getId()));
    }

    private static boolean perform(AccessibilityNodeInfo node, A11yNode shown, Object action,
            JSONObject request) throws RequestException {
        if (action instanceof JSONObject custom) {
            long id = RequestHandler.requireInteger(custom, "id");
            if (id > 0 && id <= shown.offeredLinks) {
                return A11yActions.clickLink(shown, A11yReader.copy(node), id);
            }
            for (AccessibilityAction offered : node.getActionList()) {
                if (offered.getId() == id
                        && A11yActions.isCustom(offered.getId(), offered.getLabel())) {
                    return node.performAction(offered.getId());
                }
            }
            return false;
        }
        if (!(action instanceof String name)) {
            throw new RequestException("action must be a name or an object with an id");
        }
        return switch (name) {
            case A11yActions.INCREMENT -> adjust(node, true);
            case A11yActions.DECREMENT -> adjust(node, false);
            // Android returns false for a view that already has focus. Ask even so. Each window
            // remembers its focused view, and only a request moves the keyboard to this window.
            case "focus" -> node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
                    || node.isFocused();
            case A11yActions.A11Y_FOCUS -> show(node);
            case "setText" -> {
                if (!(request.opt("text") instanceof String text)) {
                    throw new RequestException("text must be a string");
                }
                Bundle arguments = new Bundle();
                arguments.putCharSequence(
                        AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text);
                yield A11yActions.canWrite(text, shown.isSecret(), node.getText())
                        && performOffered(node, AccessibilityNodeInfo.ACTION_SET_TEXT, arguments);
            }
            case "setSelection" -> {
                if (!(request.opt("selection") instanceof JSONArray selection)
                        || selection.length() != 2
                        || !(selection.opt(0) instanceof Integer start)
                        || !(selection.opt(1) instanceof Integer end)) {
                    throw new RequestException("selection must be two integers");
                }
                Bundle arguments = new Bundle();
                arguments.putInt(
                        AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, start);
                arguments.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, end);
                yield performOffered(node, AccessibilityNodeInfo.ACTION_SET_SELECTION, arguments);
            }
            default -> {
                for (Map.Entry<Integer, String> known : A11yReader.ACTIONS.entrySet()) {
                    if (known.getValue().equals(name) && !name.equals(A11yActions.SET_PROGRESS)) {
                        yield performOffered(node, known.getKey(), null);
                    }
                }
                throw new RequestException("unknown action");
            }
        };
    }

    /**
     * The view can have changed since the snapshot. A disabled button still accepts a click from
     * a service, which no touch could give it, but it stops offering one.
     */
    private static boolean performOffered(AccessibilityNodeInfo node, int id, Bundle arguments) {
        for (AccessibilityAction offered : node.getActionList()) {
            if (offered.getId() == id) {
                return node.performAction(id, arguments);
            }
        }
        return false;
    }

    /**
     * A view takes accessibility focus only while touch exploration is on, and that would change
     * how clicks from the Mac work. So this also scrolls the view into sight, which is what the
     * Mac needs. Android's answer to that says whether it scrolled, not whether the view shows.
     */
    private static boolean show(AccessibilityNodeInfo node) {
        return node.performAction(AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS)
                || node.performAction(AccessibilityAction.ACTION_SHOW_ON_SCREEN.getId())
                || (node.refresh() && node.isVisibleToUser());
    }

    private static boolean adjust(AccessibilityNodeInfo node, boolean up) {
        AccessibilityAction scroll = up
                ? AccessibilityAction.ACTION_SCROLL_FORWARD
                : AccessibilityAction.ACTION_SCROLL_BACKWARD;
        if (node.getActionList().contains(scroll)) {
            return node.performAction(scroll.getId());
        }
        AccessibilityNodeInfo.RangeInfo range = node.getRangeInfo();
        if (range == null
                || !node.getActionList().contains(AccessibilityAction.ACTION_SET_PROGRESS)) {
            return false;
        }
        float value = A11yActions.step(range.getMin(), range.getMax(), range.getCurrent(),
                range.getType() == AccessibilityNodeInfo.RangeInfo.RANGE_TYPE_INT, up);
        if (!Float.isFinite(value)) {
            return false;
        }
        Bundle arguments = new Bundle();
        arguments.putFloat(AccessibilityNodeInfo.ACTION_ARGUMENT_PROGRESS_VALUE, value);
        return node.performAction(AccessibilityAction.ACTION_SET_PROGRESS.getId(), arguments);
    }

    private static RequestException refused() {
        return new RequestException("Android refused the action.", "refused");
    }
}
