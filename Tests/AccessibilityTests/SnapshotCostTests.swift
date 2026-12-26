import AppKit
import TestSupport
import Testing

@testable import AccessibilityBridge
@testable import PlayerCore

/// Prints what the largest snapshot costs on a Mac, from its bytes to the elements VoiceOver
/// reads. Asserts no time, because a shared runner can be slow.
@MainActor
@Suite("Cost of the largest snapshot in VoiceOver", .serialized)
struct ElementCostTests {
  private let host = NSView(frame: .zero)

  private func makeTree() -> AccessibilityTree {
    let tree = AccessibilityTree(host: host) {
      DisplayGeometry(
        video: CGRect(x: 0, y: 0, width: 540, height: 1200),
        pixels: CGSize(width: 1080, height: 2400))
    }
    tree.post = { _, _ in }
    return tree
  }

  private func depth(_ element: AndroidElement) -> Int {
    1 + (element.state.children.map(depth).max() ?? 0)
  }

  @Test func decodesAndBuildsTheElementTree() throws {
    let clock = ContinuousClock()
    var decode: [Duration] = []
    var build: [Duration] = []
    var change: [Duration] = []
    for _ in 0..<10 {
      let tree = makeTree()
      // The second snapshot changes every value, as a scrolled page does.
      for (seq, text) in [(1, "語"), (2, "字")] {
        let data = largestAccessibilitySnapshot(seq: seq, text: text)
        var decoded: GuestAccessibilitySnapshot?
        decode.append(
          try clock.measure {
            decoded = try CheckedJSON(data, bytes: 16 << 20).decode(GuestAccessibilitySnapshot.self)
          })
        let snapshot = try #require(decoded)
        let time = clock.measure { tree.apply(snapshot) }
        if seq == 1 { build.append(time) } else { change.append(time) }
      }
      let root = try #require(tree.roots.first as? AndroidElement)
      #expect(root.state.children.count == 60 && depth(root) == 101)
      #expect(!tree.truncated)
    }
    print("cost: largest snapshot, 6000 nodes, depth 101")
    printCost("decode", decode)
    printCost("build elements", build)
    printCost("change every element", change)
  }

  @Test func readsEveryRowOfTheLongestTable() throws {
    let count = 2_999
    let rows = (0..<count).map { row in
      """
      {"id":\(2 * row + 2),"role":"group","bounds":[0,0,80,8],"children":[\(2 * row + 3)]},
      {"id":\(2 * row + 3),"role":"cell","bounds":[0,0,80,8],"children":[],
       "row":\(row),"rowSpan":1,"column":0,"columnSpan":1}
      """
    }
    let children = (0..<count).map { String(2 * $0 + 2) }.joined(separator: ",")
    let json = """
      {"seq":1,"roots":[1],"focus":null,"truncated":false,"nodes":[
      {"id":1,"role":"grid","bounds":[0,0,100,80],"children":[\(children)]},
      \(rows.joined(separator: ","))]}
      """
    let snapshot = try CheckedJSON(Data(json.utf8), bytes: 16 << 20).decode(
      GuestAccessibilitySnapshot.self)
    let clock = ContinuousClock()
    var times: [Duration] = []
    for _ in 0..<5 {
      let tree = makeTree()
      tree.apply(snapshot)
      let grid = try #require(tree.roots.first as? AndroidElement)
      var visible = 0
      times.append(clock.measure { visible = grid.accessibilityVisibleRows()?.count ?? 0 })
      #expect(visible == count)
    }
    print("cost: table of \(count) rows")
    printCost("read visible rows", times)
  }
}
