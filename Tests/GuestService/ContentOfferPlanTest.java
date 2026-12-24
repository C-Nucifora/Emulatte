package org.local.emulatte.guest;

import java.util.List;

/** Host-JVM tests for ContentOfferPlan. Run them with run.sh, which needs only a JDK. */
final class ContentOfferPlanTest {
    private static int sRun;
    private static int sFailed;

    public static void main(String[] args) {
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

        test("target: picks explicit component, package resolver or null", () -> {
            check(ContentOfferPlan.chooseTarget(List.of("A"), List.of()) == null);
            check(ContentOfferPlan.chooseTarget(List.of(), List.of()) == null);

            ContentOfferPlan.Target single =
                    ContentOfferPlan.chooseTarget(List.of("A"), List.of("A"));
            equal("A", single.componentName());
            check(!single.usePackageResolver());

            ContentOfferPlan.Target filteredSingle =
                    ContentOfferPlan.chooseTarget(List.of("A", "B"), List.of("B"));
            equal("B", filteredSingle.componentName());
            check(!filteredSingle.usePackageResolver());

            ContentOfferPlan.Target allMatch =
                    ContentOfferPlan.chooseTarget(List.of("A", "B"), List.of("A", "B"));
            check(allMatch.componentName() == null);
            check(allMatch.usePackageResolver());

            ContentOfferPlan.Target partialMulti =
                    ContentOfferPlan.chooseTarget(List.of("A", "B", "C"), List.of("B", "C"));
            equal("B", partialMulti.componentName());
            check(!partialMulti.usePackageResolver());
        });

        System.out.println((sRun - sFailed) + "/" + sRun + " passed");
        if (sFailed > 0) {
            System.exit(1);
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
