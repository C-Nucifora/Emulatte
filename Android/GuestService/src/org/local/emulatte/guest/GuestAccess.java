package org.local.emulatte.guest;

import java.io.IOException;
import java.io.InputStream;
import java.util.Set;
import java.util.function.LongToIntFunction;

/** The listener and the engine establish this scope before reading any client bytes. */
final class GuestAccess {
    static final int MANAGER_PORT = 5701;
    static final int WINDOW_PORT = 5702;
    static final String FEATURE = "window-port";

    private static final int BEFORE_LEASE = 255;
    private static final Set<String> DISCOVERY = Set.of("list", "displays");
    private static final Set<String> LEASED = Set.of("displays.watch", "display.density", "launch",
            "text.attach", "clipboard.get", "clipboard.set", "content.offer", "file.import",
            "a11y.watch", "a11y.action");

    static final GuestAccess MANAGER = new GuestAccess(-1);
    private final int mDisplayPort;

    private GuestAccess(int displayPort) {
        mDisplayPort = displayPort;
    }

    static GuestAccess read(int listener, InputStream in) throws IOException, RequestException {
        if (listener == MANAGER_PORT) {
            return MANAGER;
        }
        if (listener == WINDOW_PORT) {
            int port = in.read();
            if (port == BEFORE_LEASE || (port > 0 && port < TextInputRules.PORTS)) {
                return new GuestAccess(port);
            }
        }
        // In particular, EOF must never select the manager or the pre-lease scope.
        throw denied();
    }

    boolean includes(int port) {
        return this == MANAGER || mDisplayPort == BEFORE_LEASE || mDisplayPort == port;
    }

    interface Field {
        long get(String name) throws RequestException;
    }

    void authorize(String op, Field field, LongToIntFunction enabledPort) throws RequestException {
        if (this == MANAGER || DISCOVERY.contains(op)) {
            return;
        }
        if (mDisplayPort == BEFORE_LEASE || !LEASED.contains(op)) {
            throw denied();
        }
        if ((op.equals("text.attach") || op.equals("display.density"))
                && field.get("port") != mDisplayPort) {
            throw denied();
        }
        switch (op) {
            case "launch", "display.density", "content.offer", "a11y.watch", "a11y.action" -> {
                if (enabledPort.applyAsInt(field.get("display")) != mDisplayPort) {
                    throw denied();
                }
            }
        }
    }

    private static RequestException denied() {
        return new RequestException("unknown operation");
    }
}
