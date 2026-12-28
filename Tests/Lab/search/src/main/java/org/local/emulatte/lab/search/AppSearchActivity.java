package org.local.emulatte.lab.search;

import android.app.Activity;
import android.app.appsearch.AppSearchBatchResult;
import android.app.appsearch.AppSearchManager;
import android.app.appsearch.AppSearchResult;
import android.app.appsearch.AppSearchSchema;
import android.app.appsearch.AppSearchSchema.StringPropertyConfig;
import android.app.appsearch.AppSearchSession;
import android.app.appsearch.BatchResultCallback;
import android.app.appsearch.GenericDocument;
import android.app.appsearch.PutDocumentsRequest;
import android.app.appsearch.RemoveByDocumentIdRequest;
import android.app.appsearch.SearchResult;
import android.app.appsearch.SearchResults;
import android.app.appsearch.SearchSpec;
import android.app.appsearch.SetSchemaRequest;
import android.content.SharedPreferences;
import android.os.Bundle;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ForkJoinPool;

/** One fixed document in a database used only by this check. */
public final class AppSearchActivity extends Activity {
    private static final String NAMESPACE = "lab";
    private static final String TYPE = "LabSample";
    private static final String ID = "sample";
    private static final String TOKEN = "token";

    private SharedPreferences saved;
    private TextView status;
    private Button storeButton, searchButton, deleteButton;
    private AppSearchSession session;
    private SearchResults results;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        saved = getPreferences(MODE_PRIVATE);
        LinearLayout layout = new LinearLayout(this);
        layout.setFitsSystemWindows(true);
        layout.setOrientation(LinearLayout.VERTICAL);
        storeButton = button(layout, "Store and search", this::store);
        searchButton = button(layout, "Search saved token",
                () -> search(saved.getString(TOKEN, null), false));
        deleteButton = button(layout, "Delete and verify absence", this::delete);
        status = new TextView(this);
        layout.addView(status);
        setContentView(layout);
        report(saved.contains(TOKEN) ? "Search without storing again." : "Store a token to begin.");
    }

    private Button button(LinearLayout layout, String label, Runnable action) {
        Button button = new Button(this);
        button.setText(label);
        button.setAllCaps(false);
        button.setOnClickListener(view -> {
            storeButton.setEnabled(false);
            searchButton.setEnabled(false);
            deleteButton.setEnabled(false);
            status.setText(label + "…");
            runStep(() -> open(action));
        });
        layout.addView(button);
        return button;
    }

    private void open(Runnable action) {
        AppSearchManager manager = getSystemService(AppSearchManager.class);
        if (manager == null) {
            report("FAIL AppSearch unavailable");
            return;
        }
        var context = new AppSearchManager.SearchContext.Builder("labSearch").build();
        manager.createSearchSession(context, getMainExecutor(), result -> {
            if (!ok("open", result)) return;
            session = result.getResultValue();
            runStep(action);
        });
    }

    private void store() {
        var property = new StringPropertyConfig.Builder(TOKEN)
                .setTokenizerType(StringPropertyConfig.TOKENIZER_TYPE_PLAIN)
                .setIndexingType(StringPropertyConfig.INDEXING_TYPE_EXACT_TERMS).build();
        var schema = new AppSearchSchema.Builder(TYPE).addProperty(property).build();
        var request = new SetSchemaRequest.Builder().addSchemas(schema).build();
        session.setSchema(request, ForkJoinPool.commonPool(), getMainExecutor(), result -> {
            if (ok("schema", result)) runStep(this::put);
        });
    }

    private void put() {
        String token = "lab" + UUID.randomUUID().toString().replace("-", "");
        var document = new GenericDocument.Builder<>(NAMESPACE, ID, TYPE)
                .setPropertyString(TOKEN, token).build();
        var request = new PutDocumentsRequest.Builder().addGenericDocuments(document).build();
        session.put(request, getMainExecutor(), written("store", () ->
                persist(saved.edit().putString(TOKEN, token), () -> search(token, false))));
    }

    private void persist(SharedPreferences.Editor edit, Runnable next) {
        // The test can stop this process as soon as it sees PASS.
        CompletableFuture.supplyAsync(edit::commit).whenCompleteAsync((written, error) -> {
            if (error != null || !written) {
                report("FAIL saving search query");
            } else {
                runStep(next);
            }
        }, getMainExecutor());
    }

    private void delete() {
        String token = saved.getString(TOKEN, null);
        var request = new RemoveByDocumentIdRequest.Builder(NAMESPACE).addIds(ID).build();
        session.remove(request, getMainExecutor(), written("delete", () -> search(token, true)));
    }

    private BatchResultCallback<String, Void> written(String step, Runnable next) {
        return new BatchResultCallback<>() {
            @Override
            public void onResult(AppSearchBatchResult<String, Void> batch) {
                if (ok(step, batch.getAll().get(ID))) runStep(next);
            }

            @Override
            public void onSystemError(Throwable error) {
                report("FAIL " + step + " system error");
            }
        };
    }

    private void search(String token, boolean deleted) {
        var spec = new SearchSpec.Builder().addFilterNamespaces(NAMESPACE).addFilterSchemas(TYPE)
                .setTermMatch(SearchSpec.TERM_MATCH_EXACT_ONLY).build();
        results = session.search(token, spec);
        results.getNextPage(getMainExecutor(), result -> {
            if (ok("search", result)) runStep(() -> verify(result.getResultValue(), token, deleted));
        });
    }

    private void verify(List<SearchResult> page, String token, boolean deleted) {
        if (deleted && page.isEmpty()) {
            persist(saved.edit().remove(TOKEN), () -> report("PASS deleted and no matches"));
        } else if (deleted || page.size() != 1) {
            report("FAIL search returned " + page.size() + " matches");
        } else {
            var doc = page.get(0).getGenericDocument();
            boolean match = ID.equals(doc.getId()) && NAMESPACE.equals(doc.getNamespace())
                    && TYPE.equals(doc.getSchemaType()) && token.equals(doc.getPropertyString(TOKEN));
            report(match ? "PASS found" : "FAIL wrong document");
        }
    }

    private boolean ok(String step, AppSearchResult<?> result) {
        if (result != null && result.isSuccess()) return true;
        String reason = result == null ? "missing result" : "code " + result.getResultCode();
        report("FAIL " + step + " " + reason);
        return false;
    }

    private void runStep(Runnable action) {
        if (isDestroyed() || isFinishing()) {
            close();
            return;
        }
        try {
            action.run();
        } catch (RuntimeException | LinkageError error) {
            report("FAIL AppSearch " + error.getClass().getSimpleName());
        }
    }

    private void report(String message) {
        close();
        if (isDestroyed() || isFinishing()) return;
        String token = saved.getString(TOKEN, null);
        status.setText(token == null ? message : message + "\n" + token);
        storeButton.setEnabled(true);
        searchButton.setEnabled(token != null);
        deleteButton.setEnabled(token != null);
    }

    private void close() {
        if (results != null) results.close();
        if (session != null) session.close();
        results = null;
        session = null;
    }

    @Override
    protected void onDestroy() {
        close();
        super.onDestroy();
    }
}
