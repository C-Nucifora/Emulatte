package android.os;

public class Binder {
    /** An app's threads take it over from the thread that starts them. */
    public static final InheritableThreadLocal<Integer> uid = new InheritableThreadLocal<>() {
        @Override protected Integer initialValue() { return 0; }
    };
    public static int getCallingUid() { return uid.get(); }
    public static UserHandle getCallingUserHandle() { return new UserHandle(getCallingUid() / 100_000); }
}
