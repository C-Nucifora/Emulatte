package android.system;

public class Os {
    public static Runnable onWait;

    public static int poll(StructPollfd[] sockets, int wait) throws ErrnoException {
        if (wait == 0) {
            return 0;
        }
        onWait.run();
        return 1;
    }
}
