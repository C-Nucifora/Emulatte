import Foundation
import Testing

@testable import PlayerCore

@Suite("Accessibility snapshot budgets", .offSwiftThreads)
struct GuestAccessibilityBudgetTests {
  private func node(_ id: Int, children: String = "", fields: String = "") -> String {
    """
    {"id":\(id),"role":"text","bounds":[0,0,8,8],"children":[\(children)]\(fields)}
    """
  }

  private func snapshot(_ nodes: [String], roots: String = "1") throws -> GuestAccessibilitySnapshot {
    let json = """
      {"seq":1,"roots":[\(roots)],"truncated":false,"nodes":[\(nodes.joined(separator: ","))]}
      """
    return try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
  }

  @Test(arguments: [6000, 6001])
  func keepsNodePrefixAndWarnsOnFirstRoot(count: Int) throws {
    let tree = try snapshot((1...count).map { node($0) }, roots: "2,1")
    #expect(tree.nodes.count == 6000 && tree.nodes.last?.id == 6000)
    #expect(tree.truncated == (count > 6000))
    #expect((tree.nodes[1].truncated == true) == tree.truncated)
  }

  @Test(arguments: [6000, 6001])
  func rootsAndChildrenShareReferences(count: Int) throws {
    let ids = Array(repeating: "2", count: count - 1).joined(separator: ",")
    let tree = try snapshot([node(1, children: ids), node(2)])
    #expect(tree.nodes[0].children.count == 5999)
    #expect(tree.truncated == (count > 6000))
    #expect((tree.nodes[0].truncated == true) == tree.truncated)
    let roots = try snapshot([node(1)], roots: "1," + ids)
    #expect(roots.roots.count == 6000 && roots.truncated == tree.truncated)
    #expect((roots.nodes[0].truncated == true) == tree.truncated)
  }

  @Test func visitsEachReachableIDUnderItsFirstParent() throws {
    let tree = try snapshot([
      node(4, children: "1"), node(3, children: "4"), node(2, children: "4,4"),
      node(1, children: "99,2,3"), node(4, children: "5"), node(5), node(6),
      node(0), node(-1),
    ], roots: "0,-1,1,1,4,6")
    #expect(tree.readingOrder.map(\.index) == [3, 2, 0, 1, 6])
    #expect(tree.readingOrder.map(\.parentID) == [nil, 1, 2, 1, nil])
    #expect(!tree.truncated)
  }

  @Test(arguments: [128, 129])
  func limitsReachableLevelsWithRootAtOne(count: Int) throws {
    let nodes = (1...count).map { node($0, children: $0 == count ? "" : String($0 + 1)) }
    let tree = try snapshot(nodes.reversed())
    #expect(tree.truncated == (count > 128))
    let parent = try #require(tree.nodes.first { $0.id == 128 })
    #expect(parent.children.isEmpty && (parent.truncated == true) == tree.truncated)
    #expect(tree.nodes.first { $0.id == 127 }?.children == [128])
    #expect(tree.readingOrder.map { tree.nodes[$0.index].id } == Array(1...128))
    #expect(tree.readingOrder.last?.parentID == 127)
  }

  @Test(arguments: [8, 9])
  func oversizedSelectionNeverBecomesAPair(count: Int) throws {
    let ends = (0..<count).map(String.init).joined(separator: ",")
    let tree = try snapshot([node(1, fields: #","selection":[\#(ends)]"#)])
    #expect(tree.truncated == (count > 8))
    #expect(tree.nodes[0].selection?.count == (count == 8 ? 8 : nil))
  }

  @Test(arguments: [105_000, 105_001])
  func chargesRejectedSpansAcrossNodes(count: Int) throws {
    let rejected = #"{"start":1,"end":1,"action":1}"#
    let group = Array(repeating: rejected, count: 1000).joined(separator: ",")
    var nodes = (1...104).map { node($0, fields: #","links":[\#(group)]"#) }
    let last = Array(repeating: rejected, count: count - 104_001).joined(separator: ",")
    nodes.append(node(105, fields: """
      ,"value":"ab","links":[\(last),{"start":0,"end":1,"action":2}],
      "actions":["expand",{"id":2,"label":"Link"},{"id":33554432,"label":"Save"}]
      """))
    let tree = try snapshot(nodes)
    let tail = try #require(tree.nodes.last)
    let offered = GuestAccessibilityActions(tail)
    #expect(tree.truncated == (count > 105_000))
    #expect(tail.omittedLinks == tree.truncated && tail.links?.count == 1000)
    #expect(offered.links.map(\.text) == (tree.truncated ? [] : ["a"]))
    #expect(offered.menu.map(\.name) == ["Expand", "Save"])
    #expect(offered.incomplete == tree.truncated)
  }

  private func actions(_ named: Int, _ custom: Int) -> String {
    let commands = Array(repeating: #""click""#, count: named)
    let apps = Array(repeating: #"{"id":33554432,"label":"Save"}"#, count: custom)
    return #","actions":[\#((commands + apps).joined(separator: ","))]"#
  }

  @Test(arguments: [60, 61])
  func limitsNamedActionsPerNode(count: Int) throws {
    let tree = try snapshot([node(1, fields: actions(count, 1))])
    #expect(tree.truncated == (count > 60))
    #expect(tree.nodes[0].actions?.count == 61)
    #expect(tree.nodes[0].actions?.last == .custom(id: 33554432, label: "Save"))
  }

  @Test(arguments: [90_000, 90_001])
  func limitsNamedActionsAcrossNodes(count: Int) throws {
    let full = actions(60, 0)
    var nodes = (1...1500).map { node($0, fields: full) }
    nodes.append(node(1501, fields: actions(count - 90_000, 1)))
    let tree = try snapshot(nodes)
    #expect(tree.truncated == (count > 90_000))
    #expect(tree.nodes.last?.actions == [.custom(id: 33554432, label: "Save")])
  }

  @Test(arguments: [105_000, 105_001])
  func retainsNamedCommandsAfterCustomActionsRunOut(count: Int) throws {
    let tree = try snapshot([
      node(1, fields: actions(0, count)),
      node(2, fields: actions(1, 0)),
    ])
    #expect(tree.truncated == (count > 105_000))
    #expect(tree.nodes[0].actions?.count == 105_000)
    #expect(tree.nodes[1].actions == [.named("click")])
    #expect((tree.nodes[0].truncated == true) == tree.truncated)
  }

  @Test func excessCustomActionsCannotDisplaceLaterNamedCommands() throws {
    let mixed = actions(0, 195_000).dropLast() + #","expand"]"#
    let tree = try snapshot([
      node(1, fields: String(mixed)),
      node(2, fields: #","actions":["click","focus"]"#),
    ], roots: "1,2")
    #expect(tree.truncated && tree.nodes[0].truncated == true)
    #expect(tree.nodes[0].actions?.count == 105_001)
    #expect(tree.nodes[0].actions?.last == .named("expand"))
    #expect(tree.nodes[1].actions == [.named("click"), .named("focus")])
    #expect(tree.nodes[1].truncated == nil)
  }

  @Test func rejectedNamedCommandsSpendOnlyTheirOwnAllowance() throws {
    let tree = try snapshot([
      node(1, fields: actions(90_000, 0)),
      node(2, fields: actions(1, 1)),
    ], roots: "1,2")
    #expect(tree.truncated && tree.nodes[1].truncated == true)
    #expect(tree.nodes[1].actions == [.custom(id: 33554432, label: "Save")])
  }

  @Test(arguments: [16_384, 16_385])
  func limitsUTF8WithoutSplittingAScalar(bytes: Int) throws {
    let prefix = String(repeating: "a", count: bytes - 4)
    let text = prefix + "📖"
    let tree = try snapshot([node(1, fields: """
      ,"value":"\(text)","help":"\(text)","actions":[{"id":33554432,"label":"\(text)"}]
      """)])
    let item = tree.nodes[0]
    let expected = bytes == 16_384 ? text : prefix
    #expect(tree.truncated == (bytes > 16_384))
    #expect(item.value == expected && item.help == expected)
    #expect(item.actions == [.custom(id: 33554432, label: expected)])
    #expect((item.truncated == true) == tree.truncated)
  }

  @Test(arguments: ["e\u{301}", "👩‍💻"])
  func displayedTextStopsBeforeAPartialCharacter(character: String) throws {
    let firstScalar = try #require(character.unicodeScalars.first)
    let prefix = String(repeating: "a", count: 16_384 - firstScalar.utf8.count)
    let text = prefix + character
    let tree = try snapshot([node(1, fields: """
      ,"label":"\(text)","value":"\(text)","help":"\(text)",
      "selection":[0,\(prefix.utf16.count + 1)],"actions":[{"id":33554432,"label":"\(text)"}]
      """)])
    let item = tree.nodes[0]
    #expect(tree.truncated && item.truncated == true)
    #expect(item.value == prefix && item.label == prefix && item.help == prefix)
    #expect(item.actions == [.custom(id: 33554432, label: prefix)])
    #expect(item.selection == nil)
  }

  @Test(arguments: [0, 1])
  func actionLabelsAndValuesShareSixMiB(extra: Int) throws {
    let text = String(repeating: "a", count: 16_384)
    var nodes = (1...383).map { node($0, fields: #","value":"\#(text)""#) }
    let label = String(repeating: "b", count: 16_383)
    let value = extra == 0 ? "c" : "cd"
    nodes.append(node(384, fields: #","actions":[{"id":33554432,"label":"\#(label)"}]"#))
    nodes.append(node(385, fields: #","value":"\#(value)""#))
    let tree = try snapshot(nodes)
    #expect(tree.truncated == (extra == 1))
    #expect(tree.nodes[383].actions == [.custom(id: 33554432, label: label)])
    #expect(tree.nodes[384].value == "c")
    #expect((tree.nodes[384].truncated == true) == tree.truncated)
  }

  @Test(arguments: [5462, 5463])
  func dropsRangesBeyondTheKeptUTF16Text(end: Int) throws {
    let text = String(repeating: "字", count: 5460) + "📖x"
    let tree = try snapshot([node(1, fields: """
      ,"value":"\(text)","selection":[5460,\(end)],
      "links":[{"start":5460,"end":\(end),"action":1}],
      "actions":[{"id":1,"label":"Book"},"setText"]
      """)])
    let item = tree.nodes[0]
    #expect(tree.truncated && item.truncated == true)
    #expect(item.value?.utf16.count == 5462)
    #expect(item.selection == (end == 5462 ? [5460, 5462] : nil))
    #expect(item.links?.count == (end == 5462 ? 1 : 0))
    let presentation = GuestAccessibilityActions(item)
    #expect(presentation.links.map(\.text) == (end == 5462 ? ["📖"] : []))
    #expect(presentation.menu.isEmpty)
  }

  @Test func namedCommandsSurviveAFullTextBudget() throws {
    let text = String(repeating: "a", count: 16_384)
    var nodes = (1...383).map { node($0, fields: #","value":"\#(text)""#) }
    nodes.append(node(384, fields: #","actions":[{"id":33554432,"label":"\#(text)"}]"#))
    nodes.append(node(385, fields: #","actions":["click","setText"]"#))
    let tree = try snapshot(nodes, roots: "385")
    #expect(!tree.truncated && tree.nodes.last?.truncated == nil)
    #expect(tree.nodes.last?.actions == [.named("click"), .named("setText")])
  }

  @Test(arguments: [64, 65])
  func limitsCommandNamesInUTF8WithoutShortening(bytes: Int) throws {
    let name = String(repeating: "x", count: bytes - 4) + "📖"
    let tree = try snapshot([node(1, fields: #","actions":["\#(name)","focus"]"#)])
    #expect(tree.truncated == (bytes > 64))
    let expected: [GuestAccessibilityAction] =
      bytes == 64 ? [.named(name), .named("focus")] : [.named("focus")]
    #expect(tree.nodes[0].actions == expected)
  }
}
