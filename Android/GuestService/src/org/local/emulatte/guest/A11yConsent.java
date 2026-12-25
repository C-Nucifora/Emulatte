package org.local.emulatte.guest;

import java.util.UUID;

/** A grant for an older revision cannot restart the bridge after a Settings change. */
record A11yConsent(UUID instance, UUID revision, boolean active, boolean revoked) {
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
}
