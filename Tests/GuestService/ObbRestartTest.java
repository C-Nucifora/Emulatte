package org.local.emulatte.guest;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.function.Supplier;

/** Host-JVM tests for ObbRestart. Run them with run.sh, which needs only a JDK. */
final class ObbRestartTest {
    private static final String BOOT = "0f3c5a1e-0000-4000-8000-000000000001";
    private static final Supplier<ObbRestart.Grant> ALLOWED = () -> ObbRestart.Grant.ALLOWED;
    private static final Supplier<ObbRestart.Grant> UNSET = () -> ObbRestart.Grant.UNSET;
    private static final Supplier<ObbRestart.Grant> DENIED = () -> ObbRestart.Grant.DENIED;

    private static long sNow;

    public static void main(String[] args) throws Exception {
        String status = "Name:\tguest\nGid:\t1079\t1079\t1079\t1079\nGroups:\t3003 9997 1079 20120 \nNSpid:\t1\n";
        check(ObbRestart.inGroup(status, 1079));
        check(ObbRestart.inGroup(status, 3003) && ObbRestart.inGroup(status, 20120));
        // Only the supplementary groups count, and only whole numbers.
        for (String other : new String[] {
            "", "Groups:\t\n", "Groups:\t10790 11079 107\n", "Gid:\t1079\t1079\nGroups:\t3003\n"}) {
            check(!ObbRestart.inGroup(other, 1079));
        }
        System.out.println("ok   OBB access is read from the process's own groups");

        Path folder = Files.createTempDirectory(Path.of(args[0]), "restart");
        Path record = folder.resolve("obb-restart");
        check(!due(true, record, BOOT, () -> { throw new AssertionError("asked"); }));
        check(!Files.exists(record) && sNow == 0);
        System.out.println("ok   a process with OBB access starts at once");

        check(!due(false, record, BOOT, DENIED));
        check(!Files.exists(record) && sNow == 0);
        System.out.println("ok   a denied install source starts without OBB access at once");

        check(!due(false, record, BOOT, UNSET));
        check(!Files.exists(record));
        check(sNow >= ObbRestart.GRANT_WAIT_MILLIS && sNow < ObbRestart.GRANT_WAIT_MILLIS + 1_000);
        System.out.println("ok   the wait for the install source ends");

        check(due(false, record, BOOT, () -> sNow < 900 ? ObbRestart.Grant.UNSET : ObbRestart.Grant.ALLOWED));
        check(sNow >= 900 && sNow < 2_000 && Files.readString(record).equals(BOOT));
        // The same boot again, with the access still missing.
        check(!due(false, record, BOOT, ALLOWED) && !due(false, record, BOOT, UNSET));
        check(sNow == 0);
        check(due(false, record, BOOT.replace('1', '2'), ALLOWED));
        System.out.println("ok   there is one restart per boot");

        for (Path unusable : new Path[] {folder, folder.resolve("missing").resolve("record")}) {
            expectFailure(unusable, BOOT);
        }
        expectFailure(record, "");
        System.out.println("ok   no restart without a record of it");
    }

    private static boolean due(boolean held, Path record, String boot,
            Supplier<ObbRestart.Grant> grant) throws IOException {
        sNow = 0;
        return ObbRestart.due(held, record, boot, grant, () -> sNow, millis -> sNow += millis);
    }

    private static void expectFailure(Path record, String boot) {
        try {
            due(false, record, boot, ALLOWED);
        } catch (IOException expected) {
            return;
        }
        throw new AssertionError("restarted without a record");
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }
}
