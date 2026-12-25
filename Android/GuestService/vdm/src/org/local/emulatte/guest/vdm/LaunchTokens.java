package org.local.emulatte.guest.vdm;

import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.UUID;

/** Binder objects stay in the guest. Each ticket is good for one matching launch. */
final class LaunchTokens<T> {
    /**
     * Tickets kept for one source window. An app can repeat a blocked launch without end,
     * and each ticket pins a Binder object in this persistent process. The oldest ticket
     * of the window is dropped first. Android cancels an earlier sender for the same
     * intent anyway.
     */
    static final int MAX_PER_SOURCE = 32;

    private record Entry<T>(long source, String target, T sender) {}

    // Insertion order is issue order, so the first match is the oldest.
    private final Map<String, Entry<T>> mEntries = new LinkedHashMap<>();

    String issue(long source, String target, T sender) {
        int held = 0;
        for (Entry<T> entry : mEntries.values()) {
            if (entry.source == source) held++;
        }
        for (Iterator<Entry<T>> entries = mEntries.values().iterator();
                held >= MAX_PER_SOURCE && entries.hasNext();) {
            if (entries.next().source == source) {
                entries.remove();
                held--;
            }
        }
        String ticket = UUID.randomUUID().toString();
        mEntries.put(ticket, new Entry<>(source, target, sender));
        return ticket;
    }

    T take(String ticket, long destination, String target) {
        Entry<T> entry = mEntries.get(ticket);
        if (entry == null || entry.source == destination || !entry.target.equals(target)) {
            throw new IllegalArgumentException("invalid replay destination or ticket");
        }
        mEntries.remove(ticket);
        return entry.sender;
    }

    void discard(String ticket) {
        mEntries.remove(ticket);
    }

    void close(long source) {
        mEntries.values().removeIf(entry -> entry.source == source);
    }
}
