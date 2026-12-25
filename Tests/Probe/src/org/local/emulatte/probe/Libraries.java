package org.local.emulatte.probe;

import org.json.JSONArray;
import org.json.JSONException;

import java.io.IOException;
import java.nio.file.DirectoryStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Set;
import java.util.TreeSet;

/** Read the public sonames available to this arm64 app, including OEM additions. */
final class Libraries {
    static void collect(Report report) throws JSONException {
        Set<String> names = new TreeSet<>();
        for (String partition : new String[]{"system", "vendor", "system_ext", "product"}) {
            Path directory = Path.of("/", partition, "etc");
            Path base = directory.resolve("public.libraries.txt");
            if (partition.equals("system") || !Files.notExists(base)) {
                read(report, names, base);
            }
            report.read("nativeLibraries." + directory, () -> {
                try (DirectoryStream<Path> files = Files.newDirectoryStream(directory, "public.libraries-*.txt")) {
                    for (Path file : files) {
                        read(report, names, file);
                    }
                }
            });
        }
        if (!names.isEmpty()) {
            report.root.put("nativeLibraries", new JSONArray(names));
        }
    }

    private static void read(Report report, Set<String> names, Path file) throws JSONException {
        report.read("nativeLibraries." + file, () -> parse(names, file));
    }

    static void parse(Set<String> names, Path file) throws IOException {
        for (String line : Files.readAllLines(file)) {
            String entry = line.split("#", 2)[0].trim();
            if (entry.isEmpty()) {
                continue;
            }
            String[] fields = entry.split("\\s+");
            // The optional bitness and nopreload qualifiers can appear in either order.
            if (!java.util.Arrays.asList(fields).contains("32")) {
                names.add(fields[0]);
            }
        }
    }
}
