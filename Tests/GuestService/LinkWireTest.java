package org.local.emulatte.guest;

import java.util.List;
import java.util.UUID;
import org.json.JSONArray;
import org.json.JSONObject;

final class LinkWireTest {
    private static void check(boolean ok) {
        if (!ok) throw new AssertionError("Unexpected link message");
    }

    private static JSONObject request(String operation) throws Exception {
        return new JSONObject().put("v", 1).put("op", operation);
    }

    public static void main(String[] args) throws Exception {
        check(LinkWire.FEATURE.equals("links") && !Wire.imageFeatures("").contains(LinkWire.FEATURE));
        check(LinkWire.read(request("links.watch"), false) instanceof LinkWire.Watch);
        check("ready".equals(LinkWire.ready().opt("event")));
        check("disconnected".equals(LinkWire.disconnected().opt("event")));
        check(Boolean.TRUE.equals(LinkWire.opened().opt("ok")));
        var target = new LinkWire.Target("org.example.app", "org.example.View", 3);
        var targets = (JSONArray) LinkWire.targets(List.of(target)).opt("targets");
        check(targets.length() == 1);
        String token = UUID.randomUUID().toString();
        for (String prefix : List.of("/", "/?q=", "/#")) {
            String address = "https://example.org" + prefix + token;
            var resolve = (LinkWire.Resolve) LinkWire.read(
                    request("links.resolve").put("url", address), false);
            check(resolve.link().address().equals(address));
            var open = (LinkWire.Open) LinkWire.read(request("links.open").put("url", address)
                    .put("target", targets.opt(0)).put("display", 4), false);
            check(open.display() == 4 && open.target().equals(target));
            check(address.equals(LinkWire.offer(1, 4, open.link()).opt("url")));
            check(resolve.toString().equals("links.resolve") && open.toString().equals("links.open"));
            check(!open.link().toString().contains(token));
            for (var invalid : List.of(request("links.open").put("url", address).put("display", -1),
                    request("links.resolve").put("url", address + "%"),
                    request("links.resolve").put("url", "myapp://a/" + token),
                    request(token))) {
                try {
                    LinkWire.read(invalid, false);
                    throw new AssertionError("Invalid message accepted");
                } catch (RequestException e) {
                    check(!e.toString().contains(token) && e.getCause() == null);
                }
            }
        }
        try {
            LinkWire.offer(1, 4, GuestLink.parse("myapp://invite", true));
            throw new AssertionError("Custom scheme offered to the Mac");
        } catch (RequestException expected) {
            check(expected.getMessage().equals("Invalid link message"));
        }
    }
}
