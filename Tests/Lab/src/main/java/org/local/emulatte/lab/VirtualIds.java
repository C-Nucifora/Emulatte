package org.local.emulatte.lab;

import java.util.stream.IntStream;

/** Group IDs follow the leaves so the same text view keeps its ID in either tree. */
public final class VirtualIds {
    public static final int COUNT = 2_400;
    private static final int GROUP_SIZE = 48;
    private static final int[] EMPTY = {};

    private final int host;
    private final int[] roots;
    private final int[][] groups;

    public VirtualIds(boolean grouped, int host) {
        this.host = host;
        groups = new int[grouped ? COUNT / GROUP_SIZE : 0][];
        roots = grouped ? IntStream.range(COUNT, COUNT + groups.length).toArray()
                        : IntStream.range(0, COUNT).toArray();
        for (int i = 0; i < groups.length; i++) {
            int first = i * GROUP_SIZE;
            groups[i] = IntStream.range(first, first + GROUP_SIZE).toArray();
        }
    }

    /** Return null for an unknown ID, an empty array for a leaf. */
    public int[] children(int id) {
        if (id == host) return roots;
        if (id >= 0 && id < COUNT) return EMPTY;
        if (id >= COUNT && id < COUNT + groups.length) return groups[id - COUNT];
        return null;
    }

    public int parent(int id) {
        return groups.length > 0 && id >= 0 && id < COUNT ? COUNT + id / GROUP_SIZE : host;
    }
}
