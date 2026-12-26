package org.local.emulatte.guest;

import android.net.InetAddresses;

import java.net.IDN;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.text.Normalizer;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Either side may refuse a link. The platforms handle some Unicode names differently.
 * Never include the address or a parser exception in a reply.
 */
final class GuestLink {
    static final int BYTE_LIMIT = 8192;
    private static final Set<String> BLOCKED = Set.of(
            "file", "content", "android.resource", "resource", "local", "filesystem", "jar", "about",
            "data", "javascript", "intent", "blob", "tel", "sms", "smsto", "mms", "mmsto", "mailto");
    // This catches obvious loopback names only. DNS can point to loopback or change later.
    // Local aliases, IPv6 tunnels, private and link-local addresses can reach local services.
    // Ask the person to approve the scheme and host before opening a link.
    private static final Set<String> LOCAL_NAMES = Set.of(
            "localhost", "ip6-localhost", "ip6-loopback", "localhost4", "localhost6",
            "localhost.localdomain", "localhost6.localdomain6");
    private static final Pattern LINK = Pattern.compile(
            "([a-zA-Z][a-zA-Z0-9+.\\-]*)://(\\[[0-9a-fA-F:.]+\\]|[^:/?#@%]+)(:[0-9]+)?([/?#].*)?");
    private static final Pattern HOST = Pattern.compile("[\\p{L}\\p{M}\\p{Nd}.\\-]+");

    private final String mAddress;
    private final String mHost;
    private final boolean mWeb;

    private GuestLink(String address, String host, boolean web) {
        mAddress = address;
        mHost = host;
        mWeb = web;
    }

    String address() { return mAddress; }
    String host() { return mHost; }
    boolean isWeb() { return mWeb; }

    @Override public String toString() { return "<link>"; }

    static GuestLink parse(String input, boolean allowApps) throws RequestException {
        if (input == null || input.length() > BYTE_LIMIT
                || input.getBytes(StandardCharsets.UTF_8).length > BYTE_LIMIT
                || input.codePoints().anyMatch(c -> Character.isSpaceChar(c) || Character.isISOControl(c)
                        || Character.getType(c) == Character.FORMAT
                        || Character.getType(c) == Character.SURROGATE || c == '\\')) {
            throw invalid();
        }
        Matcher parts = LINK.matcher(input);
        if (!parts.matches()) throw invalid();
        String scheme = parts.group(1).toLowerCase(Locale.ROOT);
        boolean web = scheme.equals("http") || scheme.equals("https");
        if (!web && (!allowApps || BLOCKED.contains(scheme))) throw invalid();
        String host = asciiHost(parts.group(2));
        String port = parts.group(3) == null ? "" : parts.group(3);
        String display = host;
        if (!port.isEmpty()) {
            try {
                int number = Integer.parseInt(port.substring(1));
                if (number < 1 || number > 65535) throw invalid();
                boolean standard = (scheme.equals("https") && number == 443)
                        || (scheme.equals("http") && number == 80);
                if (!standard) display += ":" + number;
            } catch (NumberFormatException e) {
                throw invalid();
            }
        }
        String tail = parts.group(4) == null ? "" : parts.group(4);
        for (int i = tail.indexOf('%'); i >= 0; i = tail.indexOf('%', i + 3)) {
            if (i + 2 >= tail.length()) throw invalid();
            int a = Character.digit(tail.charAt(i + 1), 16);
            int b = Character.digit(tail.charAt(i + 2), 16);
            if (a < 0 || b < 0 || tail.charAt(i + 1) > 127 || tail.charAt(i + 2) > 127
                    || a < 2 || a * 16 + b == 127 || a * 16 + b == 92) throw invalid();
        }
        String address = scheme + "://" + host + port + tail;
        if (address.getBytes(StandardCharsets.UTF_8).length > BYTE_LIMIT) throw invalid();
        return new GuestLink(address, display, web);
    }

    private static RequestException invalid() {
        return new RequestException("Invalid link");
    }

    private static String asciiHost(String host) throws RequestException {
        if (host.startsWith("[")) {
            // Malformed literals must never fall back to a DNS lookup.
            if (!host.endsWith("]") || !host.contains(":")) throw invalid();
            String literal = host.substring(1, host.length() - 1);
            // Android 17 accepts leading zeros in embedded IPv4 octets.
            if (literal.contains(".")) {
                String tail = literal.substring(literal.lastIndexOf(':') + 1);
                for (String octet : tail.split("\\.", -1)) {
                    if (octet.length() > 1 && octet.startsWith("0")) throw invalid();
                }
            }
            try {
                InetAddress ip = InetAddresses.parseNumericAddress(literal);
                if (ip.isLoopbackAddress() || ip.isAnyLocalAddress()) throw invalid();
                if (ip instanceof Inet6Address ipv6 && ipv6.isIPv4CompatibleAddress()
                        && ipv6.getAddress()[12] == 127) throw invalid();
            } catch (IllegalArgumentException e) {
                throw invalid();
            }
            return host;
        }
        String name = Normalizer.normalize(host.toLowerCase(Locale.ROOT), Normalizer.Form.NFC);
        if (!validName(name)) throw invalid();
        String ascii = idn(name);
        if (ascii.length() > 253 || LOCAL_NAMES.contains(ascii) || ascii.endsWith(".localhost")
                || ascii.equals("0.0.0.0")) throw invalid();
        String[] labels = ascii.split("\\.", -1);
        if (labels[labels.length - 1].matches("[0-9]+|0x[0-9a-f]*")) {
            if (labels.length != 4 || labels[0].equals("127")) throw invalid();
            for (String label : labels) {
                if (!label.matches("0|[1-9][0-9]{0,2}") || Integer.parseInt(label) > 255) {
                    throw invalid();
                }
            }
        }
        return ascii;
    }

    private static String idn(String name) throws RequestException {
        try {
            String ascii = IDN.toASCII(name, IDN.USE_STD3_ASCII_RULES);
            for (String label : ascii.split("\\.", -1)) {
                if (label.isEmpty() || label.length() > 63) throw invalid();
                if (label.startsWith("xn--")) {
                    String decoded = IDN.toUnicode(label);
                    if (decoded.equals(label) || !validName(decoded)) throw invalid();
                }
            }
            return ascii;
        } catch (RuntimeException e) {
            // ICU can throw while decoding an invalid ACE label. Never expose its input.
            throw invalid();
        }
    }

    private static boolean validName(String name) {
        return HOST.matcher(name).matches() && name.chars().noneMatch(c ->
                "ßς\u115f\u1160\u17b4\u17b5\u3164\uffa0".indexOf(c) >= 0);
    }
}
