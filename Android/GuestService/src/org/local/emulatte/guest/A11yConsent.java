package org.local.emulatte.guest;

import java.util.UUID;
import java.util.function.Consumer;

/** A grant for an older revision cannot restart the bridge after a Settings change. */
record A11yConsent(UUID instance, UUID revision, boolean active, boolean revoked) {
    /** What {@link #close} needs from Android. */
    interface Device {
        /** True only when we can confirm that we alone removed the entry. */
        boolean remove();

        void save(A11yConsent consent);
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

    /** The entry can still be absent between accepting a grant and enabling the service. */
    A11yConsent status(boolean listed, boolean published) {
        return published && !listed ? finish(false) : this;
    }

    /** A later Settings write can put the entry back before close. Record its absence now. */
    boolean checkListed(boolean listed, Consumer<A11yConsent> save) {
        if (!active) {
            return false;
        }
        if (!listed) {
            save.accept(finish(false));
        }
        return listed;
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
     * Removes our own entry before saving. Android cannot change both at once. If the process dies
     * in between, the next start sees an active session without an entry and revokes the permission.
     * Saving first could lose the choice of someone who turned the service off.
     */
    A11yConsent close(Device device) {
        A11yConsent closed = finish(device.remove());
        device.save(closed);
        return closed;
    }
}
