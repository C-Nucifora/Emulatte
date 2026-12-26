package org.local.emulatte.guest;

/**
 * What Android apps can make this service hold or send. The Mac enforces its own copy of these in
 * GuestLimits.swift.
 */
final class GuestLimits {
    /** The largest ordinary JSON reply GuestClient can read. Excludes the four-byte header. */
    static final int REPLY_BYTES = 16 << 20;

    /** FuseAppLoop.FUSE_MAX_WRITE. Android keeps a buffer this large for each open Mac file. */
    private static final int FOLDER_BUFFER_BYTES = 128 << 10;
    /** Mac files open at once. */
    static final int FOLDER_HANDLES = folderHandles(Runtime.getRuntime().maxMemory());
    /** Files and folders one app can create per share. Half of what the Mac keeps track of. */
    static final int FOLDER_CREATES_PER_APP = 125_000;

    /** UTF-16 units. macOS shows about 60 characters of a label or title. */
    static final int ALERT_LABEL = 128;
    static final int ALERT_TITLE = 256;
    /** Notification.MAX_CHARSEQUENCE_LENGTH, which its builder applies but a raw parcel can skip. */
    static final int ALERT_TEXT = 1024;
    /** NotificationManagerService.MAX_PACKAGE_NOTIFICATIONS. */
    static final int ALERTS_PER_APP = 50;
    /** Ten apps at that limit. */
    static final int ALERTS = 500;
    /**
     * An app can post or update this many alerts at once. After that the newest versions wait.
     * The Mac paces them the same way, so sending faster would only move the wait there.
     */
    static final int ALERT_BURST = 20;
    static final long ALERT_INTERVAL_MILLIS = 1_000;

    private GuestLimits() {}

    /** Gives the buffers an eighth of the heap. The rest is for all other requests. */
    static int folderHandles(long heapBytes) {
        return (int) Math.min(Integer.MAX_VALUE, heapBytes / 8 / FOLDER_BUFFER_BYTES);
    }
}
