package org.local.emulatte.guest;

/** A request failure with a message and an optional code for the host. */
final class RequestException extends Exception {
    private static final long serialVersionUID = 1L;

    private final String mCode;

    RequestException(String message) {
        this(message, null);
    }

    RequestException(String message, String code) {
        super(message);
        mCode = code;
    }

    String getCode() {
        return mCode;
    }
}
