package android.os;

public class Binder {
    public static int uid;
    public static int getCallingUid() { return uid; }
    public static UserHandle getCallingUserHandle() { return new UserHandle(uid / 100_000); }
}
