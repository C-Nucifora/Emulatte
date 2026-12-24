package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.List;

/**
 * Edits the colon-separated list in Android's {@code enabled_accessibility_services} setting.
 * Keeps every other entry as it is. Has no Android types.
 */
final class A11yServiceList {
    private A11yServiceList() {}

    static boolean contains(String list, String packageName, String className) {
        return !entries(list).equals(others(list, packageName, className));
    }

    static String add(String list, String packageName, String className) {
        List<String> entries = others(list, packageName, className);
        entries.add(packageName + "/" + className);
        return String.join(":", entries);
    }

    /** Returns null when nothing is left, which is how Android stores an empty list. */
    static String remove(String list, String packageName, String className) {
        List<String> entries = others(list, packageName, className);
        return entries.isEmpty() ? null : String.join(":", entries);
    }

    private static List<String> entries(String list) {
        List<String> entries = new ArrayList<>();
        for (String entry : (list == null ? "" : list).split(":")) {
            if (!entry.isEmpty()) {
                entries.add(entry);
            }
        }
        return entries;
    }

    private static List<String> others(String list, String packageName, String className) {
        List<String> entries = entries(list);
        // Android accepts the short form too, and Settings can write it.
        String shortName = className.startsWith(packageName + ".")
                ? className.substring(packageName.length()) : className;
        entries.removeIf(entry -> entry.equals(packageName + "/" + className)
                || entry.equals(packageName + "/" + shortName));
        return entries;
    }
}
