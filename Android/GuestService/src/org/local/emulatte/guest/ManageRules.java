package org.local.emulatte.guest;

import java.util.regex.Pattern;

/**
 * Argument checks and refusal rules for managing apps. They use no Android classes, so the host
 * tests can run them.
 */
final class ManageRules {
    static final String REFUSED = "refused";

    private static final Pattern PACKAGE_NAME =
            Pattern.compile("[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+");
    private static final int MAX_PACKAGE_NAME_LENGTH = 255;

    private ManageRules() {}

    @FunctionalInterface
    interface Query {
        boolean get() throws Exception;
    }

    static void requireUnlocked(Query ready, Query locked, Query keyguard) throws RequestException {
        String message = "Unlock Android to manage apps and their files.";
        boolean blocked;
        try {
            if (!ready.get()) {
                throw new RequestException(message);
            }
            blocked = locked.get() || keyguard.get();
        } catch (Exception unavailable) {
            throw new RequestException(message);
        }
        if (blocked) {
            throw new RequestException(message, "locked");
        }
    }

    /** A status broadcast can arrive after the activity has finished. */
    static final class UninstallWait {
        private static final int SECONDS_AFTER_PROMPT = 5;
        private int mClosedFor;

        void afterPoll(boolean closed) throws RequestException {
            if (!closed) {
                mClosedFor = 0;
            } else if (++mClosedFor > SECONDS_AFTER_PROMPT) {
                throw new RequestException("Android closed the uninstall confirmation without a result");
            }
        }
    }

    /** Takes the raw JSON value, or null if the request has no such field. */
    static boolean requireBoolean(Object value, String name) throws RequestException {
        if (value instanceof Boolean flag) {
            return flag;
        }
        throw new RequestException(name + " must be true or false");
    }

    /** The settings pages the Mac may open, as the Android actions that Settings declares. */
    static String settingsAction(String page) throws RequestException {
        return switch (page) {
            case "wifi" -> "android.settings.WIFI_SETTINGS";
            case "apps" -> "android.settings.APPLICATION_SETTINGS";
            case "notifications" -> "android.settings.NOTIFICATION_SETTINGS";
            case "display" -> "android.settings.DISPLAY_SETTINGS";
            case "languages" -> "android.settings.LOCALE_SETTINGS";
            case "datetime" -> "android.settings.DATE_SETTINGS";
            case "storage" -> "android.settings.INTERNAL_STORAGE_SETTINGS";
            case "accessibility" -> "android.settings.ACCESSIBILITY_SETTINGS";
            case "about" -> "android.settings.DEVICE_INFO_SETTINGS";
            default -> throw new RequestException("unknown settings page " + page);
        };
    }

    /** Also rejects {@code android}, the framework's own package, which has no dot. */
    static String packageName(String name) throws RequestException {
        if (name.length() > MAX_PACKAGE_NAME_LENGTH || !PACKAGE_NAME.matcher(name).matches()) {
            throw new RequestException("package is not a valid package name");
        }
        return name;
    }

    /** The Mac must not stop or damage the service that it is talking to. */
    static void refuseOwnPackage(String name, String ownPackage, String done)
            throws RequestException {
        if (name.equals(ownPackage)) {
            throw new RequestException("Emulatte Guest Service cannot be " + done, REFUSED);
        }
    }

    static void refuseAdmin(String name, boolean activeAdmin) throws RequestException {
        if (activeAdmin) {
            throw new RequestException(name + " is an active device admin", REFUSED);
        }
    }

    /** Android leaves a persistent app running when it force-stops the package. */
    static void refuseStop(String name, String ownPackage, boolean persistent)
            throws RequestException {
        refuseOwnPackage(name, ownPackage, "stopped");
        if (persistent) {
            throw new RequestException(
                    name + " is a persistent app that Android does not stop", REFUSED);
        }
    }

    /**
     * Refuses to remove the guest service or anything that came with Android. On an updated system
     * app, Android would only remove the update.
     */
    static void refuseRemoval(String name, String ownPackage, boolean system)
            throws RequestException {
        refuseOwnPackage(name, ownPackage, "uninstalled");
        if (system) {
            throw new RequestException(
                    name + " is part of Android and cannot be uninstalled", REFUSED);
        }
    }
}
