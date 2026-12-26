package android.net;

import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;

/** Host tests only. URI validates a bracketed IPv6 literal before the JDK reads its bytes. */
public final class InetAddresses {
    private InetAddresses() {}

    public static InetAddress parseNumericAddress(String address) {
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
