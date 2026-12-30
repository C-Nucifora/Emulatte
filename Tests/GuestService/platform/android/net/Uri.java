package android.net;

public record Uri(String text) {
    public String getScheme() { return java.net.URI.create(text).getScheme(); }
    public String getAuthority() { return java.net.URI.create(text).getAuthority(); }
    public static Uri parse(String text) { return new Uri(text); }
}
