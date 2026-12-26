package org.local.emulatte.guest;

import java.util.BitSet;
import java.util.SplittableRandom;

/**
 * Android also reports covered windows as removed. A returning ID must not lose its protection.
 * A collision in this bounded history can only hide extra text. Used under the secret store lock.
 */
final class A11yHistory {
    private static final int BITS = 4 * 1024 * 1024 * 8;
    // Android assigns consecutive host IDs. Reserve one bit each for presence and overflow so
    // a busy app cannot fill the field filter and immediately affect unrelated new windows.
    private static final int WINDOWS = 1 << 20;
    private static final int FIELDS = WINDOWS * 2;
    private BitSet mBits;

    void add(A11yNode.Key key) {
        if (mBits == null) {
            mBits = new BitSet(BITS);
        }
        int slot = key.window() & (WINDOWS - 1);
        mBits.set(slot);
        if (key.view() == A11yNode.WINDOW) {
            mBits.set(WINDOWS + slot);
        } else {
            field(key, true);
        }
    }

    boolean contains(A11yNode.Key key) {
        int slot = key.window() & (WINDOWS - 1);
        if (mBits == null || !mBits.get(slot)) {
            return false;
        }
        return key.view() == A11yNode.WINDOW ? mBits.get(WINDOWS + slot) : field(key, false);
    }

    /** Four positions in a Bloom filter. Never clear a bit that another key might share. */
    private boolean field(A11yNode.Key key, boolean add) {
        long windows = ((long) key.window() << 32) | Integer.toUnsignedLong(key.realWindow());
        SplittableRandom indices = new SplittableRandom(windows * 0x9e3779b97f4a7c15L + key.view());
        for (int i = 0; i < 4; i++) {
            int index = FIELDS + indices.nextInt(BITS - FIELDS);
            if (add) {
                mBits.set(index);
            } else if (!mBits.get(index)) {
                return false;
            }
        }
        return true;
    }
}
