package org.local.emulatte.guest;

import java.util.List;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/** Manager-only v1 messages. No dispatch or feature advertisement until the handlers exist. */
final class LinkWire {
    static final String FEATURE = "links";
    static final String WATCH = "links.watch";
    static final String RESOLVE = "links.resolve";
    static final String OPEN = "links.open";

    private LinkWire() {}

    record Target(String packageName, String activity, long versionCode) {
        @Override public String toString() { return "<target>"; }

        private JSONObject payload() throws JSONException {
            return new JSONObject().put("package", packageName).put("activity", activity)
                    .put("versionCode", versionCode);
        }

        private static Target read(Object value) throws RequestException {
            if (!(value instanceof JSONObject target)) throw invalid();
            String name = Arguments.packageName(text(target, "package"));
            String activity = text(target, "activity");
            long version = number(target, "versionCode");
            if (version < 0 || !activity.matches("[a-zA-Z_$][a-zA-Z0-9_$.]*")) throw invalid();
            return new Target(name, activity, version);
        }
    }

    sealed interface Request permits Watch, Resolve, Open {}
    record Watch() implements Request {
        @Override public String toString() { return WATCH; }
    }
    record Resolve(GuestLink link) implements Request {
        @Override public String toString() { return RESOLVE; }
    }
    record Open(GuestLink link, Target target, int display) implements Request {
        @Override public String toString() { return OPEN; }
    }

    static Request read(JSONObject body, boolean allowApps) throws RequestException {
        if (number(body, "v") != 1) throw invalid();
        return switch (text(body, "op")) {
            case WATCH -> new Watch();
            case RESOLVE -> new Resolve(GuestLink.parse(text(body, "url"), allowApps));
            case OPEN -> {
                long display = number(body, "display");
                if (display <= 0 || display > Integer.MAX_VALUE) throw invalid();
                yield new Open(GuestLink.parse(text(body, "url"), allowApps),
                        Target.read(body.opt("target")), (int) display);
            }
            default -> throw invalid();
        };
    }

    private static String text(JSONObject object, String key) throws RequestException {
        if (object.opt(key) instanceof String text) return text;
        throw invalid();
    }

    private static long number(JSONObject object, String key) throws RequestException {
        Object n = object.opt(key);
        if (n instanceof Integer || n instanceof Long) return ((Number) n).longValue();
        throw invalid();
    }

    private static RequestException invalid() {
        return new RequestException("Invalid link message");
    }

    // Construct these objects only at the wire boundary. Never log a JSON payload.
    static JSONObject opened() throws JSONException {
        return new JSONObject().put("v", 1).put("ok", true);
    }

    static JSONObject ready() throws JSONException {
        return opened().put("event", "ready");
    }

    static JSONObject disconnected() throws JSONException {
        return opened().put("event", "disconnected");
    }

    static JSONObject offer(long seq, int display, GuestLink link)
            throws RequestException, JSONException {
        if (seq <= 0 || display <= 0 || !link.isWeb()) throw invalid();
        return opened().put("event", "offer").put("seq", seq).put("display", display)
                .put("url", link.address());
    }

    static JSONObject targets(List<Target> matches) throws JSONException {
        JSONArray targets = new JSONArray();
        for (Target target : matches) targets.put(target.payload());
        return opened().put("targets", targets);
    }
}
