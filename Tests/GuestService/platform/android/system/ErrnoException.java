package android.system;

public class ErrnoException extends Exception {
    public int errno;
    public ErrnoException() {}
    public ErrnoException(String function, int errno) { this.errno = errno; }
    public java.io.IOException rethrowAsIOException() { return new java.io.IOException(this); }
    private static final long serialVersionUID = 1L;
}
