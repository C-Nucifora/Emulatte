package android.os;

public class Parcel {
    public int size;
    public int dataSize() { return size; }
    public static Parcel obtain() { return new Parcel(); }
    public void recycle() {}
    public void setDataPosition(int position) {}
}
