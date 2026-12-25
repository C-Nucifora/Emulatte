package org.local.emulatte.guest.vdm;

/** What a failed operation tells the host. */
final class Failure {
    private Failure() {}

    /** The class name is safe on every build. It never holds app or user data. */
    static String kind(Throwable failure) {
        return failure.getClass().getSimpleName();
    }

    /**
     * The framework's own words, such as the permission a call needs. A message can name
     * packages and activities, so only a debuggable build passes it on.
     */
    static String detail(Throwable failure, boolean debuggable) {
        String message = failure.getMessage();
        return debuggable && message != null && !message.isEmpty() ? message : null;
    }
}
