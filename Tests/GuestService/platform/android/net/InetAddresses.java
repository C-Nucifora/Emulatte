package android.net;

import java.net.InetAddress;
import java.net.URI;
import java.net.UnknownHostException;

/**
 * Host tests only. URI checks bracketed IPv6 syntax before the JDK reads the bytes.
 * Like Android 17, this accepts 1::01.2.3.4. GuestLink must reject padded octets itself.
 */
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
