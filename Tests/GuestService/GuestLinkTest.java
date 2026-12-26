package org.local.emulatte.guest;

import android.net.InetAddresses;

import java.nio.file.Files;
import java.nio.file.Path;

final class GuestLinkTest {
    private static void check(boolean pass, int line) {
        if (!pass) throw new AssertionError("Link fixture line " + line);
    }

    private static String host(String input, boolean apps) {
        try {
            return GuestLink.parse(input, apps).host();
        } catch (RequestException e) {
            return "-";
        }
    }

    public static void main(String[] args) throws Exception {
        // A stricter double would hide a missing check in GuestLink.
        InetAddresses.parseNumericAddress("1::01.2.3.4");
        int line = 0;
        for (String row : Files.readAllLines(Path.of(args[0]))) {
            line++;
            if (row.startsWith("#")) continue;
            String[] fields = row.split("\\t");
            check(fields.length == 3, line);
            String expected = fields[0].equals("swift") ? "-" : fields[1];
            check(host(fields[2], false).equals(fields[0].equals("app") ? "-" : expected), line);
            check(host(fields[2], true).equals(expected), line);
        }
        String prefix = "https://site/";
        String exact = prefix + "x".repeat(8192 - prefix.length() - 2) + "é";
        check(GuestLink.parse(exact, false).address().equals(exact), ++line);
        check(host(exact + "x", false).equals("-"), ++line);
        for (String control : new String[] {"\0", "\t", "\n", "\r", "\177", "\u202e"}) {
            check(host(prefix + control, false).equals("-"), ++line);
        }
        check(GuestLink.parse("https://BÜCHER.example:08443/%2f?x=%2B#A", false).address()
                .equals("https://xn--bcher-kva.example:08443/%2f?x=%2B#A"), ++line);
    }
}
