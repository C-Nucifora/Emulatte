package org.local.emulatte.guest;

import java.io.ByteArrayInputStream;
import java.util.List;

/** The first byte is the engine's assertion. Request fields are always untrusted. */
final class GuestAccessTest {
    private static final List<String> WINDOW = List.of("list", "displays", "displays.watch",
            "display.density", "launch", "text.attach", "clipboard.get", "clipboard.set",
            "content.offer", "file.import", "a11y.watch", "a11y.action");
    private static final List<String> MANAGER_ONLY = List.of("image.info", "icon", "install",
            "uninstall", "app.info", "app.stop", "app.settings", "app.clear.request",
            "settings.open", "location.set", "obb.list", "obb.import", "obb.remove",
            "clipboard.watch", "clock.set", "host.state", "diagnostics.log", "file.export",
            "folder.attach", "notifications.status", "notifications.request", "notifications.watch",
            "notifications.open", "notifications.dismiss", "a11y.status", "a11y.connect",
            "shutdown", "vdm.session", "vdm.frames");

    private static void check(boolean passes) {
        if (!passes) throw new AssertionError();
    }

    private interface Attempt {
        void run() throws Exception;
    }

    private static void refused(Attempt attempt) throws Exception {
        try {
            attempt.run();
            throw new AssertionError("accepted");
        } catch (RequestException e) {
            check("unknown operation".equals(e.getMessage()) && e.getCode() == null);
        }
    }

    private static GuestAccess window(int port) throws Exception {
        ByteArrayInputStream input = new ByteArrayInputStream(new byte[] {(byte) port, 42});
        GuestAccess access = GuestAccess.read(5702, input);
        check(input.read() == 42);
        return access;
    }

    private static void authorize(GuestAccess access, String op, long display, long port)
            throws RequestException {
        access.authorize(op, field -> switch (field) {
            case "display" -> display;
            case "port" -> port;
            default -> throw new AssertionError(field);
        }, id -> id == 37 ? 3 : id == 51 ? 4 : -1);
    }

    public static void main(String[] args) throws Exception {
        ByteArrayInputStream raw = new ByteArrayInputStream(Wire.frame("{}"));
        GuestAccess manager = GuestAccess.read(5701, raw);
        check(Wire.readRequest(raw).equals("{}"));
        check(manager.includes(0) && manager.includes(3));
        for (int i = 0; i <= 255; i++) {
            int port = i;
            if (port == 255 || (port >= 1 && port <= 15)) {
                check(window(port).includes(port == 255 ? 0 : port));
            } else {
                refused(() -> window(port));
            }
        }
        refused(() -> GuestAccess.read(5702, new ByteArrayInputStream(new byte[0])));
        refused(() -> GuestAccess.read(5703, raw));
        GuestAccess early = window(255);
        GuestAccess leased = window(3);
        check(early.includes(0) && early.includes(4));
        check(leased.includes(3) && !leased.includes(0) && !leased.includes(4));
        GuestAccess.Field unread = name -> { throw new AssertionError("read " + name); };
        for (String op : MANAGER_ONLY) {
            manager.authorize(op, unread, id -> -1);
            refused(() -> leased.authorize(op, unread, id -> -1));
            refused(() -> early.authorize(op, unread, id -> -1));
        }
        refused(() -> leased.authorize("future.action", unread, id -> -1));
        for (String op : WINDOW) {
            manager.authorize(op, unread, id -> -1);
            authorize(leased, op, 37, 3);
            if (op.equals("list") || op.equals("displays")) {
                early.authorize(op, unread, id -> -1);
            } else {
                refused(() -> early.authorize(op, unread, id -> -1));
            }
        }
        for (String op : List.of("launch", "content.offer", "a11y.watch", "a11y.action",
                "display.density")) {
            refused(() -> authorize(leased, op, 51, 3));
            refused(() -> authorize(leased, op, 0, 3));
            refused(() -> authorize(leased, op, 37 + (1L << 32), 3));
            refused(() -> leased.authorize(op, name -> name.equals("port") ? 3 : 37, id -> 4));
        }
        for (String op : List.of("text.attach", "display.density")) {
            refused(() -> authorize(leased, op, 37, 4));
            refused(() -> authorize(leased, op, 37, 3 + (1L << 32)));
        }
        System.out.println("pass: guest ports, operation lists and physical display leases");
    }
}
