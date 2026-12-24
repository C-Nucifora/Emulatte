package org.local.emulatte.guest;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.PriorityQueue;

/**
 * Sorts children by the traversal hints that apps set. Android already returns children in reading
 * order, so siblings without a hint keep it. Has no Android types.
 */
final class A11yOrder {
    private record Place(A11yNode parent, int depth) {}

    /** {@code moved} is the sibling whose subtree has the hint. */
    private record Rule(A11yNode first, A11yNode second, A11yNode moved) {}

    private final Map<A11yNode.Key, A11yNode> mNodes = new HashMap<>();
    private final Map<A11yNode, Place> mPlaces = new IdentityHashMap<>();
    private final Map<A11yNode, List<Rule>> mRules = new IdentityHashMap<>();

    private A11yOrder() {}

    static void apply(List<A11yNode> windows) {
        A11yOrder order = new A11yOrder();
        List<A11yNode> all = new ArrayList<>();
        for (A11yNode window : windows) {
            order.index(window, all);
        }
        for (A11yNode node : all) {
            order.rule(node, order.mNodes.get(node.before), node);
            order.rule(order.mNodes.get(node.after), node, node);
        }
        order.mRules.forEach(A11yOrder::sort);
    }

    private void index(A11yNode window, List<A11yNode> all) {
        Deque<A11yNode> pending = new ArrayDeque<>();
        mPlaces.put(window, new Place(null, 0));
        pending.push(window);
        while (!pending.isEmpty()) {
            A11yNode node = pending.pop();
            all.add(node);
            mNodes.putIfAbsent(node.key, node);
            int depth = mPlaces.get(node).depth() + 1;
            for (int i = node.children.size() - 1; i >= 0; i--) {
                A11yNode child = node.children.get(i);
                mPlaces.put(child, new Place(node, depth));
                pending.push(child);
            }
        }
    }

    /** A hint can name a node in another branch, so it moves the two branches that differ. */
    private void rule(A11yNode first, A11yNode second, A11yNode hinted) {
        if (first == null || second == null) {
            return;
        }
        A11yNode a = first;
        A11yNode b = second;
        while (mPlaces.get(a).depth() > mPlaces.get(b).depth()) {
            a = mPlaces.get(a).parent();
        }
        while (mPlaces.get(b).depth() > mPlaces.get(a).depth()) {
            b = mPlaces.get(b).parent();
        }
        if (a == b) {
            return; // One contains the other.
        }
        while (mPlaces.get(a).parent() != mPlaces.get(b).parent()) {
            a = mPlaces.get(a).parent();
            b = mPlaces.get(b).parent();
        }
        A11yNode parent = mPlaces.get(a).parent();
        if (parent != null) { // Null for two windows, whose order is front to back.
            mRules.computeIfAbsent(parent, unused -> new ArrayList<>())
                    .add(new Rule(a, b, hinted == first ? a : b));
        }
    }

    private static void sort(A11yNode parent, List<Rule> rules) {
        List<A11yNode> children = parent.children;
        // Move only the hinted node, so that the rest keep their places.
        for (Rule rule : rules) {
            if (children.indexOf(rule.first()) > children.indexOf(rule.second())) {
                children.remove(rule.moved());
                children.add(rule.moved() == rule.first()
                        ? children.indexOf(rule.second())
                        : children.indexOf(rule.first()) + 1, rule.moved());
            }
        }
        satisfy(children, rules);
    }

    /** One move can break an earlier rule. This settles the rest and changes nothing if none. */
    private static void satisfy(List<A11yNode> children, List<Rule> rules) {
        Map<A11yNode, Integer> places = new IdentityHashMap<>();
        for (A11yNode child : children) {
            places.put(child, places.size());
        }
        int[] blockers = new int[children.size()];
        Map<A11yNode, List<A11yNode>> followers = new IdentityHashMap<>();
        for (Rule rule : rules) {
            blockers[places.get(rule.second())]++;
            followers.computeIfAbsent(rule.first(), unused -> new ArrayList<>()).add(rule.second());
        }
        PriorityQueue<Integer> ready = new PriorityQueue<>();
        for (int i = 0; i < blockers.length; i++) {
            if (blockers[i] == 0) {
                ready.add(i);
            }
        }
        List<A11yNode> sorted = new ArrayList<>();
        while (!ready.isEmpty()) {
            A11yNode next = children.get(ready.remove());
            sorted.add(next);
            for (A11yNode follower : followers.getOrDefault(next, List.of())) {
                int place = places.get(follower);
                if (--blockers[place] == 0) {
                    ready.add(place);
                }
            }
        }
        // Contradictory hints leave nodes blocked. Keep the order in that case.
        if (sorted.size() == children.size()) {
            children.clear();
            children.addAll(sorted);
        }
    }
}
