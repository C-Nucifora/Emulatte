package org.local.emulatte.guest;

import android.app.Activity;
import android.app.ActivityClient;
import android.app.Service;
import android.content.ClipData;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;

import java.util.ArrayDeque;
import java.util.HashSet;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Future;

/** Hold the connection thread's callbacks while Android replaces the picker activity. */
final class ExportPickerTest {
    private static final Uri FILE = Uri.parse("content://documents/file");
    private static final Uri OTHER = Uri.parse("content://documents/other");
    private static final Uri THIRD = Uri.parse("content://documents/third");
    private static final Grants context = new Grants();
    private final ActivityClient.Task task = new ActivityClient.Task();
    private final ExportPickerActivity.Request request = new ExportPickerActivity.Request();
    private final Future<Uri> result;
    private ExportPickerActivity activity;

    /** Android installs grants before delivery and retires all starts through stopSelf(id). */
    private static final class Grants extends Context {
        private final ArrayDeque<Intent> pending = new ArrayDeque<>();
        private final TreeMap<Integer, Set<Uri>> held = new TreeMap<>();
        private ExportGrantService service = new ExportGrantService();
        private int id;
        private int failures;
        private int stopFailures;

        @Override
        public ComponentName startService(Intent intent) {
            check(intent.getComponent().getClassName().equals(ExportGrantService.class.getName()));
            check(intent.getFlags() == Intent.FLAG_GRANT_READ_URI_PERMISSION);
            check(intent.getData() == null);
            if (failures > 0) {
                failures--;
                throw new IllegalStateException();
            }
            pending.add(intent);
            return intent.getComponent();
        }

        @Override
        public boolean stopService(Intent intent) {
            check(intent.getComponent().getClassName().equals(ExportGrantService.class.getName()));
            if (stopFailures > 0) {
                stopFailures--;
                throw new IllegalStateException();
            }
            pending.clear();
            held.clear();
            service = new ExportGrantService();
            id = 0;
            return true;
        }

        private Intent install() {
            Intent start = pending.remove();
            ClipData clip = start.getClipData();
            Set<Uri> uris = new HashSet<>();
            for (int i = 0; i < clip.getItemCount(); i++) {
                check(uris.add(clip.getItemAt(i).getUri()));
            }
            held.put(++id, uris);
            return start;
        }

        void deliver() {
            Intent start = install();
            check(service.onStartCommand(start, 0, id) == Service.START_REDELIVER_INTENT);
            check(service.stoppedThrough < id);
            held.headMap(service.stoppedThrough, true).clear();
        }

        void expect(Uri... expected) {
            check(pending.isEmpty());
            check(held.size() == (expected.length == 0 ? 0 : 1));
            if (expected.length > 0) check(held.lastEntry().getValue().equals(Set.of(expected)));
        }
    }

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
        select(target, FILE);
    }

    private void select(ExportPickerActivity target, Uri uri) {
        target.onActivityResult(task.requestCode, Activity.RESULT_OK,
                new Intent().setData(uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
    }

    private void chooseFile() throws Exception {
        select(activity);
        check(!result.isDone());
        check(!task.removed);
        context.deliver();
        check(task.removed && result.isDone() && FILE.equals(result.get()));
        context.expect(FILE);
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
        context.expect();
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
        check(!task.removed && !result.isDone());
        chooseFile();
        mainCallback(request::close).run();
    }

    private void disconnectedSavePanel() throws Exception {
        chooseFile();
        activity.onDestroy();
        context.expect(FILE);
        Runnable finish = mainCallback(request::close);
        ExportPickerTest next = new ExportPickerTest();
        task.unavailable = true;
        finish.run();
        context.expect();
        task.unavailable = false;
        Looper.drain();
        check(task.removed && FILE.equals(result.get()));
        check(!next.task.removed && !next.result.isDone());
        next.chooseFile();
        mainCallback(next.request::close).run();
    }

    private void grantDenied(boolean finishDenied) throws Exception {
        task.finishDenied = finishDenied;
        if (!finishDenied) context.failures = 1;
        select(activity);
        if (finishDenied) context.deliver();
        expectRejection();
        task.finishDenied = false;
        mainCallback(request::close).run();
        check(activity.isFinishing());
        context.expect();
    }

    private void expectRejection() throws Exception {
        check(result.isDone());
        try {
            result.get();
            throw new AssertionError("offered a file or reported cancellation");
        } catch (ExecutionException e) {
            check(e.getCause() instanceof RequestException);
        }
    }

    private void invalidSelection(Intent result) throws Exception {
        activity.onActivityResult(task.requestCode, Activity.RESULT_OK, result);
        expectRejection();
        context.expect();
        mainCallback(request::close).run();
    }

    private void childFinishFails() throws Exception {
        task.childFinishFails = true;
        mainCallback(request::close).run();
        check(task.removed);
    }

    private void resumeAfterClose() throws Exception {
        task.finishDenied = true;
        mainCallback(request::close).run();
        Looper.drain();
        check(!task.removed && task.finishCalls == 2);
        task.finishDenied = false;
        activity.resume();
        check(task.removed && result.get() == null);
    }

    private void recreateAfterClose() throws Exception {
        activity.onDestroy();
        task.finishDenied = true;
        mainCallback(request::close).run();
        Looper.drain();
        create();
        check(!activity.isFinishing());
        task.finishDenied = false;
        activity.resume();
        check(task.removed && result.get() == null);
    }

    private void pendingDuplicate() throws Exception {
        select(activity);
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity);
        check(!result.isDone() && !next.result.isDone());
        check(context.pending.size() == 1);
        context.deliver();
        check(result.isDone() && FILE.equals(result.get()));
        check(next.result.isDone() && FILE.equals(next.result.get()));
        context.expect(FILE);
        mainCallback(next.request::close).run();
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void duplicatePickerRefused() throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        next.task.finishDenied = true;
        next.select(next.activity);
        next.expectRejection();
        next.task.finishDenied = false;
        mainCallback(next.request::close).run();
        check(next.task.removed);
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void concurrentExports(boolean sameFile, boolean newestFirst) throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        Uri second = sameFile ? Uri.parse("content://documents/file") : OTHER;
        next.select(next.activity, second);
        if (!sameFile) context.deliver();
        check(next.task.removed && next.result.isDone() && second.equals(next.result.get()));
        if (sameFile) context.expect(FILE);
        else context.expect(FILE, OTHER);
        mainCallback((newestFirst ? next : this).request::close).run();
        if (sameFile) {
            // A cancelled duplicate must leave the other panel readable past both timeouts.
            Looper.advance(5_000);
            Looper.advance(5_000);
        } else {
            context.deliver();
        }
        context.expect(newestFirst ? FILE : second);
        mainCallback((newestFirst ? this : next).request::close).run();
        context.expect();
    }

    private void queuedSelections() throws Exception {
        ExportPickerTest next = new ExportPickerTest();
        select(activity);
        next.select(next.activity, OTHER);
        context.deliver();
        check(!result.isDone() && !next.result.isDone());
        mainCallback(request::close).run();
        context.deliver();
        check(!next.result.isDone());
        context.deliver();
        check(next.result.isDone() && OTHER.equals(next.result.get()));
        context.expect(OTHER);
        mainCallback(next.request::close).run();
        context.expect();
    }

    private void disconnectDuringDelivery() throws Exception {
        select(activity);
        ExportGrantService old = context.service;
        Intent stale = context.install();
        mainCallback(request::close).run();
        check(result.isDone() && result.get() == null);
        context.expect();
        check(old.onStartCommand(stale, 0, 1) == Service.START_NOT_STICKY);
        check(old.stoppedThrough == 1);
    }

    private void missedDelivery() throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity, OTHER);
        context.install();
        mainCallback(next.request::close).run();
        context.deliver();
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void missedSelection() throws Exception {
        Looper.advance(60_000);
        check(!result.isDone() && !task.removed);
        select(activity);
        context.install(); // Android installed access but never delivered onStartCommand.
        Looper.advance(4_999);
        check(!result.isDone() && !task.removed && context.pending.isEmpty());
        Looper.advance(1);
        check(context.pending.size() == 1 && !result.isDone());
        context.deliver();
        check(task.removed && result.isDone() && FILE.equals(result.get()));
        Looper.advance(60_000); // The Mac save panel can stay open.
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void missedRefresh() throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity, OTHER);
        context.deliver();
        mainCallback(request::close).run();
        context.install();
        Looper.advance(5_000);
        context.deliver();
        context.expect(OTHER);
        mainCallback(next.request::close).run();
        context.expect();
    }

    private void lateSelection() throws Exception {
        select(activity);
        Looper.advance(5_000);
        check(context.pending.size() == 2);
        context.deliver(); // The original start is still valid.
        check(task.removed && result.isDone() && FILE.equals(result.get()));
        context.deliver();
        Looper.advance(5_000);
        check(task.finishCalls == 1);
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void missedAgain(boolean refused) throws Exception {
        select(activity);
        context.install();
        if (refused) context.failures = 1;
        Looper.advance(5_000);
        if (!refused) {
            context.install();
            Looper.advance(5_000);
        }
        expectRejection();
        context.expect();
        mainCallback(request::close).run();
        check(task.removed);
    }

    private void supersededDelivery() throws Exception {
        select(activity);
        context.install();
        Looper.advance(4_000);
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity, OTHER);
        Looper.advance(1_000);
        check(context.pending.size() == 1);
        context.deliver();
        check(result.isDone() && next.result.isDone());
        Looper.advance(5_000);
        context.expect(FILE, OTHER);
        mainCallback(request::close).run();
        context.install();
        mainCallback(next.request::close).run();
        Looper.advance(5_000);
        context.expect();
    }

    private void failedSelectionWithSavePanelOpen(boolean refreshDelivered) throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity, OTHER);
        context.install();
        Looper.advance(5_000);
        context.install();
        Looper.advance(5_000);
        next.expectRejection();
        mainCallback(next.request::close).run();
        check(next.task.removed && context.pending.size() == 1);
        if (refreshDelivered) {
            context.deliver();
            Looper.advance(60_000);
            context.expect(FILE);
        } else {
            // If even the confirmed set can't be delivered, the service must stop.
            context.install();
            Looper.advance(5_000);
            context.install();
            Looper.advance(5_000);
            context.expect();
        }
        mainCallback(request::close).run();
        context.expect();
    }

    private void cancelledBeforeTimeoutCleanup() throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity, OTHER);
        context.install();
        Looper.advance(5_000);
        context.install();
        // The connection closed, but its main-thread cleanup is still queued.
        Runnable cleanup = mainCallback(next.request::close);
        check(next.result.isDone() && next.result.get() == null);
        Looper.advance(5_000);
        cleanup.run();
        check(next.task.removed && context.pending.size() == 1);
        context.deliver();
        Looper.advance(60_000);
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void closedPanelBeforeRefreshCleanup() throws Exception {
        chooseFile();
        ExportPickerTest second = new ExportPickerTest();
        second.select(second.activity, OTHER);
        context.deliver();
        ExportPickerTest third = new ExportPickerTest();
        third.select(third.activity, THIRD);
        context.deliver();
        context.expect(FILE, OTHER, THIRD);
        mainCallback(third.request::close).run();
        context.install();
        Looper.advance(5_000);
        context.install();
        Runnable cleanup = mainCallback(second.request::close);
        check(second.result.isDone() && OTHER.equals(second.result.get()));
        Looper.advance(5_000);
        cleanup.run();
        check(context.pending.size() == 1);
        context.deliver();
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void duplicateDuringRefresh(boolean duringRetry) throws Exception {
        chooseFile();
        ExportPickerTest other = new ExportPickerTest();
        other.select(other.activity, OTHER);
        context.deliver();
        context.expect(FILE, OTHER);
        mainCallback(other.request::close).run();
        if (duringRetry) {
            context.install();
            Looper.advance(5_000);
        }

        ExportPickerTest duplicate = new ExportPickerTest();
        duplicate.select(duplicate.activity);
        check(!duplicate.result.isDone() && context.pending.size() == 1);
        context.deliver(); // The refresh already covers this file.
        check(duplicate.result.isDone() && FILE.equals(duplicate.result.get()));
        mainCallback(duplicate.request::close).run();
        Looper.advance(5_000);
        Looper.advance(5_000);
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void cancelledAtDeadline(boolean duringRetry) throws Exception {
        chooseFile();
        ExportPickerTest other = new ExportPickerTest();
        other.select(other.activity, OTHER);
        context.install();
        if (duringRetry) {
            Looper.advance(5_000);
            context.install();
        }
        // Closing B starts a refresh just before the old A+B deadline. Android refuses
        // the refresh, so its posted retry runs after any timer still on the queue.
        context.failures = 1;
        new Handler(Looper.getMainLooper()).post(mainCallback(other.request::close));
        Looper.advance(5_000);
        check(other.task.removed && context.pending.size() == 1);
        context.deliver();
        Looper.advance(60_000);
        context.expect(FILE);
        mainCallback(request::close).run();
        context.expect();
    }

    private void duplicateDoesNotRenewFailedRefresh() throws Exception {
        chooseFile();
        ExportPickerTest other = new ExportPickerTest();
        other.select(other.activity, OTHER);
        context.deliver();
        mainCallback(other.request::close).run();
        context.install();
        Looper.advance(5_000);
        context.install();
        ExportPickerTest duplicate = new ExportPickerTest();
        duplicate.select(duplicate.activity);
        check(!duplicate.result.isDone() && context.pending.isEmpty());
        // Rejecting a second choice of FILE cannot shrink the set of files to refresh.
        Looper.advance(5_000);
        duplicate.expectRejection();
        context.expect();
        mainCallback(duplicate.request::close).run();
        mainCallback(request::close).run();
        context.expect();
    }

    private void retryRefresh() throws Exception {
        chooseFile();
        ExportPickerTest next = new ExportPickerTest();
        next.select(next.activity, OTHER);
        context.deliver();
        context.failures = 1;
        mainCallback(request::close).run();
        context.expect(FILE, OTHER);
        Looper.drain();
        context.deliver();
        context.expect(OTHER);
        mainCallback(next.request::close).run();
        context.expect();
    }

    private void retryStop(boolean newRequest) throws Exception {
        chooseFile();
        context.stopFailures = 1;
        mainCallback(request::close).run();
        context.expect(FILE);
        if (newRequest) {
            ExportPickerTest next = new ExportPickerTest();
            next.select(next.activity, OTHER);
            Looper.drain();
            context.deliver();
            context.expect(OTHER);
            mainCallback(next.request::close).run();
        } else {
            Looper.drain();
        }
        context.expect();
    }

    private void failedRefreshDropsClosedGrants() throws Exception {
        chooseFile();
        ExportPickerTest waiting = new ExportPickerTest();
        waiting.select(waiting.activity, OTHER);
        context.failures = 2;
        mainCallback(request::close).run();
        Looper.drain();
        waiting.expectRejection();
        context.expect();
        mainCallback(waiting.request::close).run();
        check(waiting.task.removed);
    }

    private void restartAfterDelivery() throws Exception {
        select(activity);
        Intent stale = context.install();
        mainCallback(request::close).run();
        // Persistent apps can restart with the previous process's grants still held.
        context.held.put(1, Set.of(FILE));
        ExportGrantService.stop(context);
        context.expect();
        check(context.service.onStartCommand(stale, 0, 1) == Service.START_NOT_STICKY);
        check(context.service.stoppedThrough == 1);
        check(result.get() == null);
    }

    public static void main(String[] args) throws Exception {
        new ExportPickerTest().dropped();
        new ExportPickerTest().lateResult();
        new ExportPickerTest().recreated(false);
        new ExportPickerTest().recreated(true);
        new ExportPickerTest().disconnectedSavePanel();
        new ExportPickerTest().grantDenied(false);
        new ExportPickerTest().grantDenied(true);
        new ExportPickerTest().invalidSelection(new Intent().setData(FILE));
        new ExportPickerTest().invalidSelection(new Intent()
                .setData(Uri.parse("content://10@documents/file"))
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
        Intent multiple = new Intent().setData(FILE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        multiple.setClipData(ClipData.newRawUri(null, OTHER));
        new ExportPickerTest().invalidSelection(multiple);
        new ExportPickerTest().childFinishFails();
        new ExportPickerTest().resumeAfterClose();
        new ExportPickerTest().recreateAfterClose();
        new ExportPickerTest().pendingDuplicate();
        new ExportPickerTest().duplicatePickerRefused();
        for (boolean sameFile : new boolean[] {false, true}) {
            new ExportPickerTest().concurrentExports(sameFile, false);
            new ExportPickerTest().concurrentExports(sameFile, true);
        }
        new ExportPickerTest().queuedSelections();
        new ExportPickerTest().disconnectDuringDelivery();
        new ExportPickerTest().missedDelivery();
        new ExportPickerTest().missedSelection();
        new ExportPickerTest().missedRefresh();
        new ExportPickerTest().lateSelection();
        new ExportPickerTest().missedAgain(false);
        new ExportPickerTest().missedAgain(true);
        new ExportPickerTest().supersededDelivery();
        new ExportPickerTest().failedSelectionWithSavePanelOpen(true);
        new ExportPickerTest().failedSelectionWithSavePanelOpen(false);
        new ExportPickerTest().cancelledBeforeTimeoutCleanup();
        new ExportPickerTest().closedPanelBeforeRefreshCleanup();
        new ExportPickerTest().duplicateDuringRefresh(false);
        new ExportPickerTest().duplicateDuringRefresh(true);
        new ExportPickerTest().cancelledAtDeadline(false);
        new ExportPickerTest().cancelledAtDeadline(true);
        new ExportPickerTest().duplicateDoesNotRenewFailedRefresh();
        new ExportPickerTest().retryRefresh();
        new ExportPickerTest().retryStop(false);
        new ExportPickerTest().retryStop(true);
        new ExportPickerTest().failedRefreshDropsClosedGrants();
        new ExportPickerTest().restartAfterDelivery();
        context.expect();
        System.out.println("ok   export picker lifecycle and temporary read grants");
    }

    private static void check(boolean value) {
        if (!value) throw new AssertionError();
    }
}
