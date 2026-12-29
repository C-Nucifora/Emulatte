package org.local.emulatte.lab;

import java.util.Arrays;
import java.util.stream.IntStream;

/** Group IDs follow the leaves so the same text view keeps its ID in every tree. */
public final class VirtualIds {
    public static final int COUNT = 2_400;
    private static final int GROUP_SIZE = 48;
    private static final int[] EMPTY = {};

    public final int leafCount;
    private final int host;
    private final int[] roots;
    private final int[][] groups;
    private final int[] parents;

    /** If extras overlap, mixed takes precedence over grouped, then nested. */
    public VirtualIds(boolean grouped, boolean mixed, boolean nested, int host) {
        this.host = host;
        if (mixed) {
            leafCount = COUNT;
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
        } else if (nested && !grouped) {
            // Prefetching siblings after two leaves can skip the rows' descendants.
            int sections = 50;
            int rows = 10;
            int size = 2 + rows * 3;
            leafCount = sections * size;
            roots = IntStream.range(leafCount, leafCount + sections).toArray();
            groups = new int[sections * (1 + rows)][];
            for (int i = 0; i < sections; i++) {
                int first = i * size;
                int row = sections + i * rows;
                groups[i] = IntStream.concat(IntStream.range(first, first + 2),
                        IntStream.range(leafCount + row, leafCount + row + rows)).toArray();
                for (int j = 0; j < rows; j++) {
                    int start = first + 2 + j * 3;
                    groups[row + j] = IntStream.range(start, start + 3).toArray();
                }
            }
        } else {
            leafCount = COUNT;
            parents = EMPTY;
            groups = new int[grouped ? COUNT / GROUP_SIZE : 0][];
            roots = grouped ? IntStream.range(COUNT, COUNT + groups.length).toArray()
                            : IntStream.range(0, COUNT).toArray();
            for (int i = 0; i < groups.length; i++) {
                int first = i * GROUP_SIZE;
                groups[i] = IntStream.range(first, first + GROUP_SIZE).toArray();
            }
            return;
        }
        parents = new int[leafCount + groups.length];
        Arrays.fill(parents, host);
        for (int i = 0; i < groups.length; i++) {
            for (int child : groups[i]) parents[child] = leafCount + i;
        }
    }

    /** Return null for an unknown ID, an empty array for a leaf. */
    public int[] children(int id) {
        if (id == host) return roots;
        if (id >= 0 && id < leafCount) return EMPTY;
        if (id >= leafCount && id < leafCount + groups.length) return groups[id - leafCount];
        return null;
    }

    public int parent(int id) {
        if (id >= 0 && id < parents.length) return parents[id];
        return groups.length > 0 && id >= 0 && id < leafCount ? leafCount + id / GROUP_SIZE : host;
    }

    public int firstLeaf(int id) {
        while (id >= leafCount) id = groups[id - leafCount][0];
        return id;
    }

    public int lastLeaf(int id) {
        while (id >= leafCount) {
            int[] children = groups[id - leafCount];
            id = children[children.length - 1];
        }
        return id;
    }
}
