package android.os;

import android.system.ErrnoException;

public abstract class ProxyFileDescriptorCallback {
    public long onGetSize() throws ErrnoException { return 0; }
    public int onRead(long offset, int size, byte[] data) throws ErrnoException { return 0; }
    public int onWrite(long offset, int size, byte[] data) throws ErrnoException { return 0; }
    public void onFsync() throws ErrnoException {}
    public abstract void onRelease();
}
