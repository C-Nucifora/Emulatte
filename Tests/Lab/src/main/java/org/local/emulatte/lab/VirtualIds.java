package org.local.emulatte.lab;

import java.util.Arrays;
import java.util.stream.IntStream;

/** Group IDs follow the leaves so the same text view keeps its ID in every tree. */
public final class VirtualIds {
    public static final int COUNT = 2_400;
    private static final int GROUP_SIZE = 48;
    private static final int[] EMPTY = {};

    private final int host;
    private final int[] roots;
    private final int[][] groups;
    private final int[] mixedParents;

    /** Mixed takes precedence if both extras are set. */
    public VirtualIds(boolean grouped, boolean mixed, int host) {
        this.host = host;
        if (mixed) {
            // Each section starts with a 50-node subtree (layout + 49 leaves), then 49 siblings.
            // Put the 48 spare leaves first so the initial prefetch can't take all 24 sections.
            int half = 49;
            int sections = COUNT / (2 * half);
            int prefix = COUNT % (2 * half);
            roots = IntStream.concat(IntStream.range(0, prefix),
                    IntStream.range(COUNT, COUNT + sections)).toArray();
            groups = new int[2 * sections][];
            for (int i = 0; i < sections; i++) {
                int first = prefix + 2 * half * i;
                int middle = first + half;
                groups[i] = IntStream.concat(IntStream.of(COUNT + sections + i),
                        IntStream.range(middle, middle + half)).toArray();
                groups[sections + i] = IntStream.range(first, middle).toArray();
            }
            mixedParents = new int[COUNT + groups.length];
            Arrays.fill(mixedParents, host);
            for (int i = 0; i < groups.length; i++) {
                for (int child : groups[i]) mixedParents[child] = COUNT + i;
            }
            return;
        }
        mixedParents = EMPTY;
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
        if (id >= 0 && id < mixedParents.length) return mixedParents[id];
        return groups.length > 0 && id >= 0 && id < COUNT ? COUNT + id / GROUP_SIZE : host;
    }

    /** Only the first child of a layout can itself be a layout. */
    public int firstLeaf(int id) {
        while (id >= COUNT) id = groups[id - COUNT][0];
        return id;
    }
}
