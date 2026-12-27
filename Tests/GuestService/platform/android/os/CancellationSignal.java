package android.os;

public class CancellationSignal {
    public interface OnCancelListener { void onCancel(); }

    public volatile boolean cancelled;
    /** Runs once the provider listens. */
    public volatile Runnable onListen = () -> {};
    private OnCancelListener listener;

    public boolean isCanceled() { return cancelled; }
    public void throwIfCanceled() { if (cancelled) throw new IllegalStateException("cancelled"); }

    public void cancel() {
        OnCancelListener told;
        synchronized (this) {
            cancelled = true;
            told = listener;
        }
        if (told != null) told.onCancel();
    }

    public void setOnCancelListener(OnCancelListener listener) {
        synchronized (this) { this.listener = listener; }
        if (listener != null && cancelled) listener.onCancel();
        if (listener != null) onListen.run();
    }
}
