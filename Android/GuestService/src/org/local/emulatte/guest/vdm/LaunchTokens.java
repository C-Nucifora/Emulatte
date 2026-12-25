package org.local.emulatte.guest.vdm;

import java.util.HashMap;
import java.util.Map;
import java.util.UUID;

/** Binder objects stay in the guest. Each ticket is good for one matching launch. */
final class LaunchTokens<T> {
    private record Entry<T>(long source, String target, T sender) {}

    private final Map<String, Entry<T>> mEntries = new HashMap<>();

    String issue(long source, String target, T sender) {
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
