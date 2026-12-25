package org.local.emulatte.guest;

import java.util.UUID;

/** A grant for an older revision cannot restart the bridge after a Settings change. */
record A11yConsent(UUID instance, UUID revision, boolean active, boolean revoked) {
    /** What {@link #close} needs from Android. */
    interface Device {
        boolean listed();

        void save(A11yConsent consent);

        /** Returns false, and changes nothing, if the entry has already gone. */
        boolean remove();
    }

    static A11yConsent fresh() {
        return new A11yConsent(UUID.randomUUID(), UUID.randomUUID(), false, false);
    }

    A11yConsent begin(String requested) throws RequestException {
        if (!revision.toString().equalsIgnoreCase(requested)) {
            throw new RequestException("Accessibility sharing needs permission.", "revoked");
        }
        return new A11yConsent(instance, revision, true, false);
    }

    /** Check before removing our own entry, including after a crash or a lost socket. */
    A11yConsent finish(boolean listed) {
        if (!active) {
            return this;
        }
        return listed ? new A11yConsent(instance, revision, false, false)
                : new A11yConsent(instance, UUID.randomUUID(), false, true);
    }

    /**
     * Saves before removing our own entry, so a crash in between does not look like a revocation.
     * Someone can turn the service off while the save waits for the disk, so the removal checks
     * again.
     */
    A11yConsent close(Device device) {
        boolean listed = device.listed();
        A11yConsent closed = finish(listed);
        device.save(closed);
        if (listed && !device.remove()) {
            closed = finish(false);
            device.save(closed);
        }
        return closed;
    }
}
