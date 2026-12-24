package org.local.emulatte.guest;

import java.util.List;

/** Host-JVM tests for ManageRules. Run them with run.sh, which needs only a JDK. */
final class ManageRulesTest {
    private static final String OWN = "org.local.emulatte.guest";

    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("only a confirmed unlock allows management and OBB access", () -> {
            ManageRules.Query yes = () -> true;
            ManageRules.Query no = () -> false;
            ManageRules.Query failed = () -> { throw new Exception(); };
            ManageRules.requireUnlocked(yes, no, no);
            rejected("Unlock", "locked", () -> ManageRules.requireUnlocked(yes, yes, no));
            rejected("Unlock", "locked", () -> ManageRules.requireUnlocked(yes, no, yes));
            rejected("Unlock", null, () -> ManageRules.requireUnlocked(no, no, no));
            rejected("Unlock", null, () -> ManageRules.requireUnlocked(failed, no, no));
            rejected("Unlock", null, () -> ManageRules.requireUnlocked(yes, failed, no));
            rejected("Unlock", null, () -> ManageRules.requireUnlocked(yes, no, failed));
        });
        test("package: ordinary names pass through", () -> {
            for (String name : new String[] {"com.example", "org.example.app_2", OWN}) {
                equal(name, Arguments.packageName(name));
            }
        });
        test("package: malformed names and the framework package are rejected", () -> {
            for (String name : new String[] {
                "android", "com", ".com.example", "com.example.", "com..example", "com.1example",
                "com.example/x", "com.example x", "package:com.example", "com.example\n",
                "com." + "a".repeat(220)}) {
                rejected("valid package name", null, () -> Arguments.packageName(name));
            }
            Arguments.packageName("com." + "a".repeat(219));
        });
        test("uninstall: wait only after the prompt is gone", () -> {
            ManageRules.UninstallWait wait = new ManageRules.UninstallWait();
            for (int i = 0; i < 20; i++) {
                wait.afterPoll(false);
            }
            wait.afterPoll(true);
            wait.afterPoll(false);
            for (int i = 0; i < 5; i++) {
                wait.afterPoll(true);
            }
            rejected("without a result", null, () -> wait.afterPoll(true));
        });
        test("uninstall: an ordinary app may be removed", () ->
                ManageRules.refuseRemoval("com.example", OWN, false));
        test("uninstall: system apps are refused", () ->
                rejected("com.android.settings is part of Android", "refused",
                        () -> ManageRules.refuseRemoval("com.android.settings", OWN, true)));
        test("uninstall: the guest service is refused by name, system or not", () -> {
            for (boolean system : new boolean[] {true, false}) {
                rejected("Emulatte Guest Service", "refused",
                        () -> ManageRules.refuseRemoval(OWN, OWN, system));
            }
        });

        test("install and OBB: names that differ only by case share storage", () -> {
            List<String> installed = List.of("com.example.game", "com.example.other");
            ManageRules.refuseSharedStorage("com.example.game", installed);
            ManageRules.refuseSharedStorage("com.example.new", installed);
            rejected("com.example.game. Their names differ only by case", null,
                    () -> ManageRules.refuseSharedStorage("com.example.Game", installed));
            rejected("com.example.Game. Their names differ only by case", null,
                    () -> ManageRules.refuseSharedStorage("com.example.game",
                            List.of("com.example.game", "com.example.Game")));
        });

        test("stop and uninstall: active device admins are refused", () -> {
            ManageRules.refuseAdmin("com.example", false);
            rejected("active device admin", "refused",
                    () -> ManageRules.refuseAdmin("com.example", true));
        });

        test("stop: persistent apps and the guest service are refused", () -> {
            ManageRules.refuseStop("com.example", OWN, false);
            rejected("persistent", "refused",
                    () -> ManageRules.refuseStop("com.android.phone", OWN, true));
            rejected("Emulatte Guest Service cannot be stopped", "refused",
                    () -> ManageRules.refuseStop(OWN, OWN, true));
        });

        test("own package: only the guest service is refused, with what was asked", () -> {
            ManageRules.refuseOwnPackage("com.example", OWN, "stopped");
            ManageRules.refuseOwnPackage(OWN + ".other", OWN, "stopped");
            rejected("Emulatte Guest Service cannot be stopped", "refused",
                    () -> ManageRules.refuseOwnPackage(OWN, OWN, "stopped"));
        });

        test("settings: each allowed page maps to its action", () -> {
            String[][] pages = {
                {"wifi", "WIFI_SETTINGS"}, {"apps", "APPLICATION_SETTINGS"},
                {"notifications", "NOTIFICATION_SETTINGS"}, {"display", "DISPLAY_SETTINGS"},
                {"languages", "LOCALE_SETTINGS"}, {"datetime", "DATE_SETTINGS"},
                {"storage", "INTERNAL_STORAGE_SETTINGS"},
                {"accessibility", "ACCESSIBILITY_SETTINGS"}, {"about", "DEVICE_INFO_SETTINGS"}};
            for (String[] page : pages) {
                equal("android.settings." + page[1], ManageRules.settingsAction(page[0]));
            }
        });
        test("settings: actions, other pages and other spellings are rejected", () -> {
            for (String page : new String[] {
                "android.settings.WIFI_SETTINGS", "security", "developer", "Wifi", "wifi ", ""}) {
                rejected("unknown settings page", null, () -> ManageRules.settingsAction(page));
            }
        });

        test("location: report success only when the setting matches", () -> {
            for (boolean requested : new boolean[] {false, true}) {
                ManageRules.checkLocation(requested, requested);
                rejected("location setting", "refused",
                        () -> ManageRules.checkLocation(requested, !requested));
            }
        });

        test("boolean: only JSON true and false are accepted", () -> {
            equal(true, ManageRules.requireBoolean(true, "enabled"));
            equal(false, ManageRules.requireBoolean(false, "enabled"));
            for (Object value : new Object[] {null, "true", "false", 0, 1}) {
                rejected("enabled must be true or false", null,
                        () -> ManageRules.requireBoolean(value, "enabled"));
            }
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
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

    /** A null code means the reply must not carry one. */
    private static void rejected(String message, String code, Body body) throws Exception {
        try {
            body.run();
        } catch (RequestException e) {
            if (!e.getMessage().contains(message)) {
                throw new AssertionError(
                        "\"" + message + "\" missing from: " + e.getMessage(), e);
            }
            equal(String.valueOf(code), String.valueOf(e.getCode()));
            return;
        }
        throw new AssertionError("expected RequestException with \"" + message + "\"");
    }

    private static void equal(Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
