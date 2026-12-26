package android.os;

public class Parcel {
    public static Parcel obtain() { throw new AssertionError(); }
    public void recycle() {}
    public void setDataPosition(int position) {}
}
