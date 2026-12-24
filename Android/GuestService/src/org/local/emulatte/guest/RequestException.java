package org.local.emulatte.guest;

/** A failure whose message is sent to the host as the reply's error. */
final class RequestException extends Exception {
    private static final long serialVersionUID = 1L;

    RequestException(String message) {
        super(message);
    }
}
