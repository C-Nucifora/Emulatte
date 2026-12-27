package org.local.emulatte.guest;

/**
 * What Android apps can make this service hold or send. The Mac enforces its own copy of these in
 * GuestLimits.swift.
 */
final class GuestLimits {
    /** The largest ordinary JSON reply GuestClient can read. Excludes the four-byte header. */
    static final int REPLY_BYTES = 16 << 20;

    /** Mac files open at once. An app opened from Finder may open 256 and needs half for itself. */
    static final int FOLDER_HANDLES = 128;
    /** Half of those, so one app cannot lock the others out. */
    static final int FOLDER_HANDLES_PER_APP = FOLDER_HANDLES / 2;
    /** Files and folders one app can create per share. Half of what the Mac keeps track of. */
    static final int FOLDER_CREATES_PER_APP = 125_000;

    /**
     * How long an open waits for the app's own close of the same Mac file, which can still be on
     * its way. Well under the five seconds after which Android calls an app unresponsive.
     */
    static final int FOLDER_SAVE_WAIT_MILLIS = 2_000;
    /** Opens that wait at once. Each holds one of the 15 threads that serve all calls from apps. */
    static final int FOLDER_SAVE_WAITS = 4;
    /** Half of those, so one app cannot take the wait away from the others. */
    static final int FOLDER_SAVE_WAITS_PER_APP = FOLDER_SAVE_WAITS / 2;

    /** UTF-16 units. macOS shows about 60 characters of a label or title. */
    static final int ALERT_LABEL = 128;
    static final int ALERT_TITLE = 256;
    /** Notification.MAX_CHARSEQUENCE_LENGTH, which its builder applies but a raw parcel can skip. */
    static final int ALERT_TEXT = 1024;
    /** NotificationManagerService.MAX_PACKAGE_NOTIFICATIONS. */
    static final int ALERTS_PER_APP = 50;
    /** Ten apps at that limit. */
    static final int ALERTS = 500;
    /** An app can post or update this many alerts at once. After that the newest versions wait. */
    static final int ALERT_BURST = 20;
    static final long ALERT_INTERVAL_MILLIS = 1_000;

    private GuestLimits() {}
}
