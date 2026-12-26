package org.local.emulatte.guest;

import java.util.BitSet;
import java.util.SplittableRandom;

/**
 * A fixed Bloom filter for discarded keys. Android also reports covered windows as removed.
 * A returning ID must not lose its protection. A collision can only hide extra text.
 * Accessed under the secret store's lock.
 */
final class A11yHistory {
    private static final int BITS = 4 * 1024 * 1024 * 8;
    private final BitSet mBits = new BitSet();

    void add(A11yNode.Key key) {
        visit(key, true);
    }

    boolean contains(A11yNode.Key key) {
        return !mBits.isEmpty() && visit(key, false);
    }

    private boolean visit(A11yNode.Key key, boolean add) {
        long windows = ((long) key.window() << 32) | Integer.toUnsignedLong(key.realWindow());
        SplittableRandom indices = new SplittableRandom(windows * 0x9e3779b97f4a7c15L + key.view());
        for (int i = 0; i < 4; i++) {
            int index = indices.nextInt(BITS);
            if (add) {
                mBits.set(index);
            } else if (!mBits.get(index)) {
                return false;
            }
        }
        return true;
    }
}
