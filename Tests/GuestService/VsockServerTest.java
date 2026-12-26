package org.local.emulatte.guest;

import android.os.ParcelFileDescriptor;
import android.system.Os;

import java.io.RandomAccessFile;
import java.nio.file.Files;
import java.nio.file.Path;

/** Serve one real framed request over a seekable descriptor and observe socket calls. */
final class VsockServerTest {
    public static void main(String[] args) throws Exception {
        Path path = Path.of(args[0], "window-socket");
        var serve = VsockServer.class.getDeclaredMethod("serve", ParcelFileDescriptor.class, long.class);
        serve.setAccessible(true);
        for (boolean removed : new boolean[] {false, true}) {
            try (RandomAccessFile file = new RandomAccessFile(path.toFile(), "rw")) {
                file.setLength(0);
                file.write(3);
                file.write(Wire.frame("{}"));
                long request = file.length();
                file.seek(0);
                RequestHandler handler = new RequestHandler();
                handler.remove = removed;
                Os.shutdown = null;
                Os.timeout = -1;
                serve.invoke(new VsockServer(handler, 5702), new ParcelFileDescriptor(file.getFD()), 0L);
                if (!handler.handled || handler.timeout != 0) {
                    throw new AssertionError("first frame timeout reached the stream");
                }
                if (removed) {
                    if (Os.shutdown != file.getFD() || file.length() != request) {
                        throw new AssertionError("removal must disconnect before the reply");
                    }
                } else if (Os.shutdown != null || file.length() <= request) {
                    throw new AssertionError("an active panel must receive its reply");
                }
                if (handler.context.displays.listener != null) {
                    throw new AssertionError("listener leaked");
                }
            }
        }
        Files.delete(path);
        System.out.println("pass: server clears the deadline and interrupts removed panels");
    }
}
