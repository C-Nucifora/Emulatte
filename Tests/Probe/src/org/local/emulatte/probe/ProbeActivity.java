package org.local.emulatte.probe;

import android.app.Activity;
import android.os.Bundle;
import android.util.Log;
import android.widget.TextView;

import java.io.File;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;

public final class ProbeActivity extends Activity {
    private boolean started;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        TextView line = new TextView(this);
        line.setText("Report: " + new File(getExternalFilesDir(null), "report.json"));
        setContentView(line);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (!started) {
            started = true;
            new Thread(this::collect, "probe").start();
        }
    }

    private void collect() {
        try {
            File directory = getExternalFilesDir(null);
            if (directory == null) {
                throw new IllegalStateException("Shared storage unavailable");
            }
            File output = new File(directory, "report.json");
            Files.deleteIfExists(output.toPath());
            Report report = new Report();
            new Devices(this, report).collect();
            new Media(this, report).collect();
            Graphics.collect(this, report);
            File pending = new File(directory, "report.tmp");
            Files.writeString(pending.toPath(), report.root.toString(2) + "\n");
            Files.move(pending.toPath(), output.toPath(), StandardCopyOption.ATOMIC_MOVE);
        } catch (Exception error) {
            Log.e("EmulatteProbe", "Cannot write report", error);
        } finally {
            runOnUiThread(this::finishAndRemoveTask);
        }
    }
}
