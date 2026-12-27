package android.content.res;

public class Resources {
    public static Resources getSystem() { return new Resources(); }
    public int getIdentifier(String name, String type, String pkg) { return name.equals("accessibilityActionClickOnClickableSpan") ? 1 : 0; }
}
