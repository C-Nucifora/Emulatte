package android.net;

public record Uri(String text) {
    public static Uri parse(String text) { return new Uri(text); }
}
