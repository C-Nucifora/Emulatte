package org.local.emulatte.guest;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.function.Function;
import java.util.regex.Pattern;

/**
 * Request checks, MIME normalization and intent selection for content.offer. Has no Android types
 * so the host tests can run it.
 */
final class ContentOfferPlan {
    static final String ACTION_SEND = "android.intent.action.SEND";
    static final String ACTION_SEND_MULTIPLE = "android.intent.action.SEND_MULTIPLE";
    static final String ACTION_VIEW = "android.intent.action.VIEW";

    static final String MIME_TEXT_PLAIN = "text/plain";
    static final String MIME_OCTET_STREAM = "application/octet-stream";
    static final String MIME_ANY = "*/*";

    static final int MAX_PACKAGE_NAME_LENGTH = 255;

    private static final Pattern PACKAGE_NAME =
            Pattern.compile("[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+");
    private static final Pattern CONCRETE_MIME =
            Pattern.compile("[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+");

    /** One intent shape to resolve against the target package, in priority order. */
    record Candidate(
            String action,
            String mimeType,
            boolean needsReadGrant,
            boolean dataUri,
            List<String> requiredFileMimeTypes) {}

    private ContentOfferPlan() {}

    static boolean matchesDisplay(String requestedPackage, int requestedDisplay,
            String topPackage, int display, int user, boolean focused, boolean visible) {
        return user == 0 && display == requestedDisplay && focused && visible
                && requestedPackage.equals(topPackage);
    }

    static String validatePackageName(String packageName) throws RequestException {
        if (packageName == null || packageName.isEmpty()
                || packageName.length() > MAX_PACKAGE_NAME_LENGTH
                || !PACKAGE_NAME.matcher(packageName).matches()) {
            throw new RequestException("package is not a valid package name");
        }
        return packageName;
    }

    static String validateFileName(String name) throws RequestException {
        if (name == null || name.isEmpty() || name.equals(".") || name.equals("..")
                || name.indexOf('/') >= 0 || name.indexOf('\0') >= 0) {
            throw new RequestException("each file must be a single file name");
        }
        return name;
    }

    /** Returns a lowercase extension without the leading dot, or null if the name has none. */
    static String fileExtension(String name) {
        if (name == null) {
            return null;
        }
        int dot = name.lastIndexOf('.');
        if (dot <= 0 || dot == name.length() - 1) {
            return null;
        }
        return name.substring(dot + 1).toLowerCase(Locale.ROOT);
    }

    /**
     * Normalizes a concrete MIME type by trimming, stripping parameters and lowercasing. Wildcard,
     * missing or malformed values fall back to {@link #MIME_OCTET_STREAM}.
     */
    static String normalizeMimeType(String raw) {
        if (raw == null) {
            return MIME_OCTET_STREAM;
        }
        int semi = raw.indexOf(';');
        String base = (semi >= 0 ? raw.substring(0, semi) : raw).trim().toLowerCase(Locale.ROOT);
        if (CONCRETE_MIME.matcher(base).matches()) {
            return base;
        }
        return MIME_OCTET_STREAM;
    }

    /** Computes the narrowest MIME type covering every file in a multi-file share. */
    static String commonMimeType(List<String> mimeTypes) {
        if (mimeTypes == null || mimeTypes.isEmpty()) {
            throw new IllegalArgumentException("mimeTypes must not be empty");
        }
        String first = normalizeMimeType(mimeTypes.get(0));
        String primary = first.substring(0, first.indexOf('/'));
        boolean allEqual = true;
        boolean samePrimary = true;
        for (int i = 1; i < mimeTypes.size(); i++) {
            String current = normalizeMimeType(mimeTypes.get(i));
            if (!current.equals(first)) {
                allEqual = false;
            }
            if (!current.substring(0, current.indexOf('/')).equals(primary)) {
                samePrimary = false;
            }
        }
        if (allEqual) {
            return first;
        }
        if (samePrimary) {
            return primary + "/*";
        }
        return MIME_ANY;
    }

    /** Plain text is always offered via ACTION_SEND with text/plain. */
    static List<Candidate> planForText() {
        return List.of(new Candidate(ACTION_SEND, MIME_TEXT_PLAIN, false, false, List.of()));
    }

    /**
     * One file tries ACTION_SEND first and falls back to ACTION_VIEW. Multiple files use
     * ACTION_SEND_MULTIPLE with their common MIME type and per-file compatibility types.
     */
    static List<Candidate> planForFiles(List<String> mimeTypes) {
        if (mimeTypes == null || mimeTypes.isEmpty()) {
            throw new IllegalArgumentException("mimeTypes must not be empty");
        }
        if (mimeTypes.size() == 1) {
            String mime = normalizeMimeType(mimeTypes.get(0));
            List<String> required = List.of(mime);
            return List.of(
                    new Candidate(ACTION_SEND, mime, true, false, required),
                    new Candidate(ACTION_VIEW, mime, true, true, required));
        }
        List<String> normalized = new ArrayList<>(mimeTypes.size());
        Set<String> distinct = new LinkedHashSet<>();
        for (String raw : mimeTypes) {
            String mime = normalizeMimeType(raw);
            normalized.add(mime);
            distinct.add(mime);
        }
        String common = commonMimeType(normalized);
        return List.of(new Candidate(
                ACTION_SEND_MULTIPLE, common, true, false, List.copyOf(distinct)));
    }

    /** A wildcard can match activities that accept only some of the offered files. */
    static String chooseTarget(Candidate candidate, List<String> exported,
            Function<String, Set<String>> matchingType) {
        List<String> compatible = new ArrayList<>(exported);
        if (candidate.mimeType().contains("*")) {
            for (String type : candidate.requiredFileMimeTypes()) {
                if (compatible.isEmpty()) {
                    return null;
                }
                compatible.retainAll(matchingType.apply(type));
            }
        }
        // Even a package-scoped intent can resolve to Android's resolver on a tie.
        return compatible.isEmpty() ? null : compatible.get(0);
    }
}
