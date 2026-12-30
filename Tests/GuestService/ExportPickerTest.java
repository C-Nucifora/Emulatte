package org.local.emulatte.guest;

import android.app.Activity;
import android.app.ActivityClient;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Looper;

import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Future;

/** Hold the connection thread's callbacks while Android replaces the picker activity. */
final class ExportPickerTest {
    private static final Uri FILE = Uri.parse("content://documents/file");
    private final Context context = new Context();
    private final ActivityClient.Task task = new ActivityClient.Task();
    private final ExportPickerActivity.Request request = new ExportPickerActivity.Request();
    private final Future<Uri> result;
    private ExportPickerActivity activity;

    private ExportPickerTest() throws RequestException {
        result = request.choose(context);
        create();
    }

    private void create() {
        activity = new ExportPickerActivity();
        activity.intent = context.startedActivity;
        activity.task = task;
        activity.onCreate(null);
        check(task.requestCode >= 0 && !task.removed);
    }

    private void select(ExportPickerActivity target) {
        target.onActivityResult(task.requestCode, Activity.RESULT_OK,
                new Intent().setData(FILE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
    }

    private void chooseFile() throws Exception {
        select(activity);
        check(task.moved && result.isDone() && FILE.equals(result.get()));
    }

    private static Runnable mainCallback(Runnable work) throws InterruptedException {
        CompletableFuture.runAsync(work).join();
        return Looper.take();
    }

    private void dropped() throws Exception {
        activity.onDestroy();
        request.checkTask();
        Looper.drain();
        check(!result.isDone());
        task.removed = true;
        task.unavailable = true;
        request.checkTask();
        Looper.drain();
        check(!result.isDone());
        task.unavailable = false;
        mainCallback(request::checkTask).run();
        check(result.isDone() && result.get() == null);
        mainCallback(request::close).run();
    }

    private void lateResult() throws Exception {
        Runnable finish = mainCallback(request::close);
        check(result.isDone() && result.get() == null);
        select(activity);
        check(!task.moved);
        finish.run();
        check(task.removed);
    }

    private void recreated(boolean discardAgain) throws Exception {
        ExportPickerActivity old = activity;
        old.onDestroy();
        task.removed = true;
        Runnable missing = mainCallback(request::checkTask);
        // Android can reuse the token and even discard the replacement before this reply.
        task.removed = false;
        create();
        if (discardAgain) activity.onDestroy();
        missing.run();
        check(!task.removed && !result.isDone());
        if (discardAgain) create();
        select(old);
        check(!task.moved && !result.isDone());
        chooseFile();
        mainCallback(request::close).run();
    }

    private void disconnectedSavePanel() throws Exception {
        chooseFile();
        activity.onDestroy();
        check(!task.removed);
        Runnable finish = mainCallback(request::close);
        ExportPickerTest next = new ExportPickerTest();
        task.unavailable = true;
        finish.run();
        check(!task.removed);
        task.unavailable = false;
        Looper.drain();
        check(task.removed && FILE.equals(result.get()));
        check(!next.task.removed && !next.result.isDone());
        next.chooseFile();
        mainCallback(next.request::close).run();
    }

    public static void main(String[] args) throws Exception {
        new ExportPickerTest().dropped();
        new ExportPickerTest().lateResult();
        new ExportPickerTest().recreated(false);
        new ExportPickerTest().recreated(true);
        new ExportPickerTest().disconnectedSavePanel();
        System.out.println("ok   export picker cancellation, recreation and save panel cleanup");
    }

    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }
}
