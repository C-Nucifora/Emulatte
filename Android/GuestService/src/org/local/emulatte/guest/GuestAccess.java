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

    private static final Set<String> LEASED = Set.of("displays", "displays.watch", "display.density",
            "text.attach", "clipboard.get", "clipboard.set", "a11y.watch", "a11y.action");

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
            if (port > 0 && port < TextInputRules.PORTS) {
                return new GuestAccess(port);
            }
        }
        // In particular, EOF must never select the manager.
        throw denied();
    }

    boolean includes(int port) {
        return this == MANAGER || mDisplayPort == port;
    }

    interface Field {
        long get(String name) throws RequestException;
    }

    void authorize(String op, Field field, LongToIntFunction enabledPort) throws RequestException {
        if (this == MANAGER) {
            return;
        }
        if (!LEASED.contains(op)) {
            throw denied();
        }
        if ((op.equals("text.attach") || op.equals("display.density"))
                && field.get("port") != mDisplayPort) {
            throw denied();
        }
        switch (op) {
            case "display.density", "a11y.watch", "a11y.action" -> {
                if (enabledPort.applyAsInt(field.get("display")) != mDisplayPort) {
                    throw denied();
                }
            }
        }
    }

    static RequestException denied() {
        return new RequestException("unknown operation");
    }
}
