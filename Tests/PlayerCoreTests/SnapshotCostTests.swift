import Foundation
import TestSupport
import Testing

@testable import PlayerCore

/// Prints how long the largest snapshot takes to decode. Asserts no time, because a shared runner
/// can be slow.
@Suite("Cost of the largest snapshot")
struct SnapshotCostTests {
  @Test func decodes() throws {
    let data = largestAccessibilitySnapshot()
    var times: [Duration] = []
    for _ in 0..<10 {
      var snapshot: GuestAccessibilitySnapshot?
      times.append(
        try ContinuousClock().measure {
          snapshot = try CheckedJSON(data, bytes: 16 << 20).decode(GuestAccessibilitySnapshot.self)
        })
      let tree = try #require(snapshot)
      #expect(tree.nodes.count == 6_000 && !tree.truncated)
      #expect(tree.nodes.reduce(0) { $0 + ($1.value?.utf8.count ?? 0) } == 1_043_826)
    }
    print("cost: largest snapshot, 6000 nodes, depth 101, \(data.count) bytes")
    printCost("decode", times)
  }
}
