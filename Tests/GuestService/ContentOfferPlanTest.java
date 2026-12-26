package org.local.emulatte.guest;

import java.util.List;
import java.util.Set;

/** Host-JVM tests for ContentOfferPlan. Run them with run.sh, which needs only a JDK. */
final class ContentOfferPlanTest {
    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
        test("lock: only ignore a nonsecure keyguard on images without swipe", () -> {
            for (int bits = 0; bits < 32; bits++) {
                boolean ready = (bits & 1) != 0;
                boolean locked = (bits & 2) != 0;
                boolean showing = (bits & 4) != 0;
                boolean disabled = (bits & 8) != 0;
                boolean secure = (bits & 16) != 0;
                SharingState state = SharingState.check(() -> ready, () -> locked, () -> showing,
                        () -> disabled, () -> secure);
                if (!ready) {
                    equal(SharingState.UNAVAILABLE, state);
                    check(denialCode(state) == null);
                } else if (locked || (showing && (secure || !disabled))) {
                    equal("locked", denialCode(state));
                } else {
                    state.require("unlock");
                }
            }
        });
        test("lock: failed queries deny sharing without asking for an unlock", () -> {
            SharingState.Query yes = () -> true;
            SharingState.Query no = () -> false;
            SharingState.Query failed = () -> { throw new java.io.IOException(); };
            for (SharingState blocked : List.of(
                    SharingState.check(failed, no, no, yes, no),
                    SharingState.check(yes, failed, no, yes, no),
                    SharingState.check(yes, no, failed, yes, no),
                    SharingState.check(yes, no, yes, failed, no),
                    SharingState.check(yes, no, yes, yes, failed))) {
                equal(SharingState.UNAVAILABLE, blocked);
                check(denialCode(blocked) == null);
            }
            equal("locked", denialCode(SharingState.check(yes, yes, failed, failed, failed)));
            // A PIN set while the earlier answers were on their way still counts.
            boolean[] secure = {false};
            equal(SharingState.LOCKED, SharingState.check(yes, no, yes, () -> {
                secure[0] = true;
                return true;
            }, () -> secure[0]));
        });
        test("storage: a volume that attaches late is worth a short wait", () -> {
            int[] calls = {0};
            long[] slept = {0};
            equal("row", StorageWait.retry(() -> {
                if (++calls[0] < 4) {
                    throw new IllegalArgumentException("Volume external_primary not found");
                }
                return "row";
            }, millis -> slept[0] += millis));
            check(calls[0] == 4 && slept[0] == 3 * StorageWait.POLL_MILLIS);
        });
        test("storage: the wait ends and other failures do not wait", () -> {
            long[] slept = {0};
            for (RuntimeException failure : new RuntimeException[] {
                    new IllegalArgumentException(), new SecurityException()}) {
                slept[0] = 0;
                try {
                    StorageWait.retry(() -> {
                        throw failure;
                    }, millis -> slept[0] += millis);
                    throw new AssertionError("no failure");
                } catch (RuntimeException e) {
                    check(e == failure);
                }
                check(slept[0] == (failure instanceof IllegalArgumentException
                        ? StorageWait.LIMIT_MILLIS : 0));
            }
        });
        test("package: valid Android package names pass and malformed ones fail", () -> {
            equal("com.example.notes", ContentOfferPlan.validatePackageName("com.example.notes"));
            equal("a.b_1.c2", ContentOfferPlan.validatePackageName("a.b_1.c2"));
            String maxValid = "a." + "b".repeat(ContentOfferPlan.MAX_PACKAGE_NAME_LENGTH - 2);
            equal(maxValid, ContentOfferPlan.validatePackageName(maxValid));

            for (String bad : new String[] {
                null, "", "single", "com..empty", ".leading.dot", "1com.example",
                "com.example.bad-dash", "com.example/act", "com.example ",
                "a." + "b".repeat(ContentOfferPlan.MAX_PACKAGE_NAME_LENGTH - 1),
            }) {
                rejected("valid package name", () -> ContentOfferPlan.validatePackageName(bad));
            }
        });

        test("file: single file names pass and traversal or NUL names fail", () -> {
            for (String good : new String[] {
                "notes.pdf", "photo (1).png", ".hidden", "_.nomedia", "a..b",
            }) {
                equal(good, ContentOfferPlan.validateFileName(good));
            }
            for (String bad : new String[] {
                null, "", ".", "..", "dir/file.txt", "/abs.txt", "file.txt/", "bad\0name",
            }) {
                rejected("single file name", () -> ContentOfferPlan.validateFileName(bad));
            }
        });

        test("extension: extracts lowercase extension only after a non-leading dot", () -> {
            equal("jpg", ContentOfferPlan.fileExtension("Photo.JPG"));
            equal("gz", ContentOfferPlan.fileExtension("archive.tar.gz"));
            check(ContentOfferPlan.fileExtension(".gitignore") == null);
            check(ContentOfferPlan.fileExtension("Makefile") == null);
            check(ContentOfferPlan.fileExtension("trailing.") == null);
            check(ContentOfferPlan.fileExtension(null) == null);
        });

        test("mime: normalizes case and parameters and rejects wildcards or junk", () -> {
            equal("image/png", ContentOfferPlan.normalizeMimeType("IMAGE/PNG"));
            equal("text/plain", ContentOfferPlan.normalizeMimeType(" text/plain; charset=utf-8 "));
            equal("application/vnd.android.package-archive",
                    ContentOfferPlan.normalizeMimeType("application/vnd.android.package-archive"));
            for (String bad : new String[] {
                null, "", "   ", "*/*", "image/*", "*/png", "text", "a/b/c", "bad type/sub", ";a=b",
            }) {
                equal(ContentOfferPlan.MIME_OCTET_STREAM,
                        ContentOfferPlan.normalizeMimeType(bad));
            }
        });

        test("common mime: identical keeps exact, same primary uses type/*, mixed uses */*", () -> {
            equal("image/png", ContentOfferPlan.commonMimeType(List.of("image/png", "IMAGE/PNG")));
            equal("image/*", ContentOfferPlan.commonMimeType(List.of("image/png", "image/jpeg")));
            equal("text/*", ContentOfferPlan.commonMimeType(
                    List.of("text/plain; charset=utf-8", "text/csv")));
            equal("*/*", ContentOfferPlan.commonMimeType(List.of("image/png", "application/pdf")));
            equal("*/*", ContentOfferPlan.commonMimeType(List.of("image/png", "video/mp4")));
            // Unknown MIME normalizes to application/octet-stream.
            equal("application/*", ContentOfferPlan.commonMimeType(
                    java.util.Arrays.asList(null, "application/pdf")));
            equal("*/*", ContentOfferPlan.commonMimeType(
                    java.util.Arrays.asList(null, "text/plain")));
        });

        test("plan: plain text uses ACTION_SEND text/plain without a read grant", () -> {
            List<ContentOfferPlan.Candidate> plan = ContentOfferPlan.planForText();
            equal(1, plan.size());
            ContentOfferPlan.Candidate only = plan.get(0);
            equal(ContentOfferPlan.ACTION_SEND, only.action());
            equal("text/plain", only.mimeType());
            check(!only.needsReadGrant());
            check(!only.dataUri());
            check(only.requiredFileMimeTypes().isEmpty());
        });

        test("plan: single file tries ACTION_SEND first then ACTION_VIEW fallback", () -> {
            List<ContentOfferPlan.Candidate> plan =
                    ContentOfferPlan.planForFiles(List.of("APPLICATION/PDF"));
            equal(2, plan.size());

            ContentOfferPlan.Candidate send = plan.get(0);
            equal(ContentOfferPlan.ACTION_SEND, send.action());
            equal("application/pdf", send.mimeType());
            check(send.needsReadGrant());
            check(!send.dataUri());
            equal(List.of("application/pdf"), send.requiredFileMimeTypes());

            ContentOfferPlan.Candidate view = plan.get(1);
            equal(ContentOfferPlan.ACTION_VIEW, view.action());
            equal("application/pdf", view.mimeType());
            check(view.needsReadGrant());
            check(view.dataUri());
            equal(List.of("application/pdf"), view.requiredFileMimeTypes());
        });

        test("plan: multiple files use ACTION_SEND_MULTIPLE with distinct required types", () -> {
            List<ContentOfferPlan.Candidate> plan = ContentOfferPlan.planForFiles(
                    List.of("image/png", "video/mp4", "IMAGE/PNG"));
            equal(1, plan.size());
            ContentOfferPlan.Candidate multi = plan.get(0);
            equal(ContentOfferPlan.ACTION_SEND_MULTIPLE, multi.action());
            equal("*/*", multi.mimeType());
            check(multi.needsReadGrant());
            check(!multi.dataUri());
            equal(List.of("image/png", "video/mp4"), multi.requiredFileMimeTypes());

            List<ContentOfferPlan.Candidate> sameFamily = ContentOfferPlan.planForFiles(
                    List.of("image/png", "image/webp"));
            equal("image/*", sameFamily.get(0).mimeType());
            equal(List.of("image/png", "image/webp"), sameFamily.get(0).requiredFileMimeTypes());

            List<ContentOfferPlan.Candidate> identical = ContentOfferPlan.planForFiles(
                    List.of("text/plain", "text/plain"));
            equal("text/plain", identical.get(0).mimeType());
            equal(List.of("text/plain"), identical.get(0).requiredFileMimeTypes());
        });

        test("target: pin the first compatible activity even when several match", () -> {
            ContentOfferPlan.Candidate text = ContentOfferPlan.planForText().get(0);
            check(ContentOfferPlan.chooseTarget(text, List.of(), type -> Set.of()) == null);
            equal("A", ContentOfferPlan.chooseTarget(text, List.of("A"), type -> Set.of()));
            equal("B", ContentOfferPlan.chooseTarget(text, List.of("B", "A"), type -> Set.of()));
        });

        test("target: a mixed offer requires every MIME type in one activity", () -> {
            ContentOfferPlan.Candidate mixed = ContentOfferPlan.planForFiles(
                    List.of("image/png", "video/mp4")).get(0);
            equal("B", ContentOfferPlan.chooseTarget(mixed, List.of("A", "B", "C"),
                    type -> type.equals("image/png") ? Set.of("A", "B") : Set.of("B", "C")));
            check(ContentOfferPlan.chooseTarget(mixed, List.of("A", "B"),
                    type -> type.equals("image/png") ? Set.of("A") : Set.of("B")) == null);
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
        }
    }

    private static String denialCode(SharingState state) {
        try {
            state.require("unlock");
            throw new AssertionError("sharing was allowed");
        } catch (RequestException e) {
            return e.getCode();
        }
    }

    private interface Body {
        void run() throws Exception;
    }

    private static void test(String name, Body body) {
        sRun++;
        try {
            body.run();
            System.out.println("ok   " + name);
        } catch (Throwable t) {
            sFailed++;
            System.out.println("FAIL " + name);
            t.printStackTrace(System.out);
        }
    }

    private static void rejected(String message, Body body) throws Exception {
        try {
            body.run();
        } catch (RequestException e) {
            if (e.getMessage().contains(message)) {
                return;
            }
            throw new AssertionError("\"" + message + "\" missing from: " + e.getMessage(), e);
        }
        throw new AssertionError("expected RequestException with \"" + message + "\"");
    }

    private static void check(boolean condition) {
        if (!condition) {
            throw new AssertionError();
        }
    }

    private static void equal(Object expected, Object actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("expected " + expected + ", got " + actual);
        }
    }
}
