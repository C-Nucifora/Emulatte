package org.local.emulatte.guest;

import java.util.Arrays;
import java.util.TimeZone;
import java.util.regex.Pattern;

/** Request argument checks that use no Android classes, so the host tests can run them. */
final class Arguments {
    static final int DEFAULT_ICON_PIXELS = 192;
    static final int MIN_ICON_PIXELS = 48;
    /**
     * A 1024 px ARGB bitmap is 4 MiB. Even if PNG cannot compress it, its Base64 stays under 6 MiB,
     * well inside the 16 MiB reply frame that the Mac accepts.
     */
    static final int MAX_ICON_PIXELS = 1024;

    /**
     * 2026-01-01 and 2100-01-01 UTC. No Android 17 image is older than the first. The range also
     * catches a time sent in seconds, microseconds or nanoseconds.
     */
    static final long MIN_CLOCK_MILLIS = 1_767_225_600_000L;
    static final long END_CLOCK_MILLIS = 4_102_444_800_000L;

    // PackageInstallerService silently drops an expected package name it considers malformed, and
    // the package check with it, so malformed names must be rejected here.
    private static final Pattern PACKAGE_NAME =
            Pattern.compile("[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+");
    // FrameworkParsingPackageUtils reserves 32 bytes of a 255-byte filename.
    private static final int MAX_PACKAGE_NAME_LENGTH = 223;

    private Arguments() {}

    static String packageName(String packageName) throws RequestException {
        if (packageName.length() > MAX_PACKAGE_NAME_LENGTH
                || !PACKAGE_NAME.matcher(packageName).matches()) {
            throw new RequestException("package is not a valid package name");
        }
        return packageName;
    }

    static int density(long id, long port, long dpi, int enabledPort) throws RequestException {
        if (id <= 0 || id > Integer.MAX_VALUE || port <= 0) {
            throw new RequestException("expected a secondary display and port");
        }
        if (dpi < 72 || dpi > 640) {
            throw new RequestException("density must be between 72 and 640 dpi");
        }
        if (enabledPort != port) {
            throw new RequestException("display is no longer available on that port");
        }
        return (int) dpi;
    }

    /** Takes the raw JSON value, or null if the request has no size. */
    static int iconPixels(Object size) throws RequestException {
        if (size == null) {
            return DEFAULT_ICON_PIXELS;
        }
        if (!(size instanceof Integer || size instanceof Long)) {
            throw new RequestException("size must be an integer");
        }
        long pixels = ((Number) size).longValue();
        if (pixels < MIN_ICON_PIXELS || pixels > MAX_ICON_PIXELS) {
            throw new RequestException("size " + pixels + " is outside "
                    + MIN_ICON_PIXELS + ".." + MAX_ICON_PIXELS);
        }
        return (int) pixels;
    }

    static long clockMillis(long millis) throws RequestException {
        if (millis < MIN_CLOCK_MILLIS || millis >= END_CLOCK_MILLIS) {
            throw new RequestException("millis " + millis + " is not between 2026 and 2099");
        }
        return millis;
    }

    /** Android would accept an unknown ID here and fall back to GMT. */
    static String timeZone(String id) throws RequestException {
        if (!Arrays.asList(TimeZone.getAvailableIDs()).contains(id)) {
            throw new RequestException("timezone " + id + " is not a known Olson ID");
        }
        return id;
    }
}
