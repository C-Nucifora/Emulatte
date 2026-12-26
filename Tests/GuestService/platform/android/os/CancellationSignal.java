package android.os;

public class CancellationSignal {
    public boolean cancelled;
    public boolean isCanceled() { return cancelled; }
    public void throwIfCanceled() { if (cancelled) throw new IllegalStateException("cancelled"); }
}
