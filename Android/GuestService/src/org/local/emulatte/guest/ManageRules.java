package org.local.emulatte.guest;

/**
 * Argument checks and refusal rules for managing apps. They use no Android classes, so the host
 * tests can run them.
 */
final class ManageRules {
    static final String REFUSED = "refused";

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

    static void checkLocation(boolean requested, boolean actual) throws RequestException {
        if (requested != actual) {
            throw new RequestException("Android did not apply the location setting", REFUSED);
        }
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

    /** The Mac must not stop or damage the service that it is talking to. */
    static void refuseOwnPackage(String name, String ownPackage, String done)
            throws RequestException {
        if (name.equals(ownPackage)) {
            throw new RequestException("Emulatte Guest Service cannot be " + done, REFUSED);
        }
    }

    /**
     * Shared storage ignores case, but package names do not. When Android installs com.example.Game
     * it gives that app the expansion directory of com.example.game, with the files in it.
     */
    static void refuseSharedStorage(String name, Iterable<String> installed)
            throws RequestException {
        for (String other : installed) {
            if (other.equalsIgnoreCase(name) && !other.equals(name)) {
                throw new RequestException(name + " would take over the game data of " + other
                        + ". Their names differ only by case.");
            }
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
