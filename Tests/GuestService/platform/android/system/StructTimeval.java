package android.system;

public record StructTimeval(long millis) {
    public static StructTimeval fromMillis(long millis) { return new StructTimeval(millis); }
}
