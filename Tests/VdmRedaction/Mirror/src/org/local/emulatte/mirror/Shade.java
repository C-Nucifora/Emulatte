package org.local.emulatte.mirror;

import android.accessibilityservice.AccessibilityServiceInfo;
import android.app.UiAutomation;
import android.os.SystemClock;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

/** Only return fixture labels, never other notification text. */
final class Shade {
    private final UiAutomation mUi;
    private final long mTimeout;

    Shade(UiAutomation ui, long timeout) {
        mUi = ui;
        mTimeout = timeout;
        AccessibilityServiceInfo info = ui.getServiceInfo();
        info.flags |= AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS;
        ui.setServiceInfo(info);
    }

    String await(String expected) {
        long end = SystemClock.elapsedRealtime() + mTimeout;
        String state;
        do {
            // The active window may still be the app on the secondary display.
            boolean hidden = false;
            boolean original = false;
            for (AccessibilityWindowInfo window : mUi.getWindows()) {
                AccessibilityNodeInfo root = window.getRoot();
                if (root == null || !"com.android.systemui".equals(root.getPackageName())) continue;
                hidden |= visible(root, "Lab public");
                original |= visible(root, "Lab private");
            }
            state = hidden && original ? "both" : hidden ? "public" : original ? "private" : "missing";
            if (state.equals(expected)) break;
            SystemClock.sleep(100);
        } while (SystemClock.elapsedRealtime() < end);
        return state;
    }

    private boolean visible(AccessibilityNodeInfo root, String text) {
        if (root == null) return false;
        for (AccessibilityNodeInfo node : root.findAccessibilityNodeInfosByText(text)) {
            if (node.isVisibleToUser() && node.getText() != null && text.contentEquals(node.getText())) {
                return true;
            }
        }
        return false;
    }

    // The private and public RemoteViews put black text on different solid backgrounds.
    // Require matching runs on both sides of dark glyphs. A blank card cannot pass.
    static String label(byte[] pixels, int width, int height) {
        boolean original = false;
        boolean replacement = false;
        for (int y = 0; y < height; y++) {
            int run = 0;
            int left = 0;
            int last = 0;
            boolean ink = false;
            for (int x = 0, i = y * width * 4; x < width; x++, i += 4) {
                int r = pixels[i] & 255;
                int g = pixels[i + 1] & 255;
                int b = pixels[i + 2] & 255;
                int colour = b < 240 ? 0 : r > 240 && g < 16 ? 1 : g > 240 && r < 16 ? 2 : 0;
                run = colour == last ? run + 1 : 1;
                last = colour;
                if (left != 0 && (r | g | b) < 64) ink = true;
                if (colour == 0 || run != 16) continue;
                if (ink && left == colour) {
                    if (colour == 1) original = true;
                    else replacement = true;
                }
                left = colour;
                ink = false;
            }
        }
        return original && replacement ? "both" : original ? "private" : replacement ? "public" : "unknown";
    }
}
