package android.system;

public class OsConstants {
    public static final int AF_VSOCK = 40, SOCK_STREAM = 1, SOCK_CLOEXEC = 2,
            VMADDR_CID_ANY = -1, VMADDR_CID_HOST = 2, SOL_SOCKET = 1, SO_RCVTIMEO = 20, SO_SNDTIMEO = 21,
            SHUT_RDWR = 2;
    public static final int POLLIN = 1;
    public static final int EINTR = 4, EIO = 5, EBADF = 9, EACCES = 13, EBUSY = 16, ECANCELED = 125;
}
