package android.net;

import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;

/** Host tests only. URI validates a bracketed IPv6 literal before the JDK reads its bytes. */
public final class InetAddresses {
    private InetAddresses() {}

    public static InetAddress parseNumericAddress(String address) {
        // Android rejects leading zeros in dotted IPv4 octets. The JDK accepts them.
        if (address.contains(".")) {
            for (String octet : address.substring(address.lastIndexOf(':') + 1).split("\\.", -1)) {
                if (octet.length() > 1 && octet.startsWith("0")) throw new IllegalArgumentException();
            }
        }
        String literal = "[" + address + "]";
        if (!literal.equals(URI.create("http://" + literal).getHost())) {
            throw new IllegalArgumentException();
        }
        try {
            return InetAddress.getByName(literal);
        } catch (UnknownHostException e) {
            throw new IllegalArgumentException();
        }
    }
}
