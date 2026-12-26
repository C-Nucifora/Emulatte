package android.system;

public class ErrnoException extends Exception {
    public int errno;
    public java.io.IOException rethrowAsIOException() { return new java.io.IOException(this); }
    private static final long serialVersionUID = 1L;
}
