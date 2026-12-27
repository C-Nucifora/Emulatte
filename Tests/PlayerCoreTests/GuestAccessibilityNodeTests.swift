import Foundation
import Testing

@testable import PlayerCore

@Suite("Guest accessibility nodes", .offSwiftThreads)
struct GuestAccessibilityNodeTests {
  private func node(_ fields: String, id: Int = 1) throws -> GuestAccessibilityNode {
    let json = """
      {"id":\(id),"bounds":[0,0,80,20],"children":[],\(fields)}
      """
    return try JSONDecoder().decode(GuestAccessibilityNode.self, from: Data(json.utf8))
  }

  @Test func readsOptionalMetadataIndependentlyOfSnapshotTruncation() throws {
    let json = """
      {"seq":3,"roots":[1,2],"truncated":true,"nodes":[
        {"id":1,"role":"button","bounds":[0,0,80,20],"children":[],"label":"Open",
         "heading":true,"paneTitle":"Inbox","containerTitle":"Messages","truncated":true},
        {"id":2,"role":"text","bounds":[0,20,80,40],"children":[],"value":"Complete"}]}
      """
    let snapshot = try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
    #expect(snapshot.truncated)
    let button = try #require(snapshot.nodes.first)
    #expect(button.heading == true)
    #expect(button.role == .button)
    #expect(button.paneTitle == "Inbox")
    #expect(button.containerTitle == "Messages")
    #expect(button.truncated == true)
    #expect(snapshot.nodes.last?.truncated == nil)
  }

  @Test func keepsOptionalHeaderReferencesAndUsesOnlyKnownTotals() throws {
    let table = try node(#""role":"grid","rows":12,"columns":4"#)
    let row = try node(#""role":"heading","header":"row","value":"March""#, id: 2)
    let column = try node(#""role":"cell","header":"column","label":"Revenue""#, id: 3)
    let cell = try node(
      #""role":"cell","row":2,"column":1,"rowHeader":2,"columnHeader":3,"label":"42""#, id: 4)
    #expect(cell.label == "42")
    #expect(cell.tableContext(in: table, rowTitle: row, columnTitle: column)
      == "March, Revenue, row 3 of 12, column 2 of 4")
    let sparse = try node(#""role":"grid","columns":1"#)
    let span = try node(
      #""role":"cell","row":7,"rowSpan":3,"column":3,"rowHeader":2,"columnHeader":3"#, id: 4)
    #expect(span.tableContext(in: sparse, rowTitle: row, columnTitle: column)
      == "March, Revenue, row 8 through 10, column 4")
    let repeated = try node(#""role":"cell","row":2,"rowHeader":2,"label":"March""#, id: 4)
    #expect(repeated.tableContext(in: table, rowTitle: row, columnTitle: nil) == "row 3 of 12")
    #expect(cell.tableContext(in: table, rowTitle: column, columnTitle: row) == nil)
    #expect(cell.tableContext(in: table, rowTitle: nil, columnTitle: nil) == nil)
  }

  @Test(arguments: ["👩🏽‍💻", "e\u{301}"])
  func limitsEachRepeatedHeaderToWholeCharacters(character: String) throws {
    let table = try node(#""role":"grid","rows":12"#)
    let cell = try node(#""role":"cell","row":2,"rowHeader":2,"columnHeader":3"#, id: 4)
    let prefix = String(repeating: "r", count: 99) + character
    let full = prefix + String(repeating: "x", count: 3900)
    let row = try node(#""role":"heading","header":"row","value":"\#(full)""#, id: 2)
    let column = try node(#""role":"cell","header":"column","label":"\#(character)\#(full)""#, id: 3)
    let context = cell.tableContext(in: table, rowTitle: row, columnTitle: column)
    #expect(context == prefix + ", " + character + String(repeating: "r", count: 99) + ", row 3 of 12")
    #expect(row.value == full && column.label == character + full)
  }

  @Test func ignoresPrivateUnknownAndMissingHeaderMetadata() throws {
    let table = try node(#""role":"grid","futureField":{"version":2}"#)
    let old = try node(#""role":"cell","row":0,"column":0"#)
    #expect(old.header == nil && old.rowHeader == nil && old.columnHeader == nil)
    let item = try node(#""role":"cell","rowHeader":2,"row":9223372036854775807"#)
    for fields in [
      #""role":"textField","value":"Draft","header":"row","columnHeader":3"#,
      #""role":"cell","label":"Secret","password":true,"header":"row","rowHeader":3"#,
      #""role":"cell","label":"Name","header":"unknown""#,
    ] {
      let source = try node(fields, id: 2)
      #expect(source.header == nil && source.rowHeader == nil && source.columnHeader == nil)
      #expect(item.tableContext(in: table, rowTitle: source, columnTitle: nil) == nil)
    }
    let row = try node(#""role":"cell","header":"row","label":"March""#, id: 2)
    #expect(item.tableContext(in: table, rowTitle: row, columnTitle: nil) == "March")
  }

  @Test func decodesFieldDetailsAndInlineLinkActions() throws {
    let field = try node(#""role":"textField","error":"Too short","labeledBy":7"#)
    #expect(field.error == "Too short")
    #expect(field.labeledBy == 7)
    let control = try node(#""role":"switch","roleDescription":"Schalter""#)
    #expect(control.roleDescription == "Schalter")
    let text = try node(
      #""role":"text","value":"😀 Help","links":[{"start":3,"end":7,"action":2}]"#)
    #expect(text.links == [.init(start: 3, end: 7, action: 2)])
  }

  @Test(arguments: ["textField", "textArea"])
  func rejectsLabelsCopiedFromEditorsByOlderGuests(role: String) throws {
    let json = """
      {"seq":1,"roots":[1,2,3,4],"truncated":false,"nodes":[
        {"id":1,"role":"textField","bounds":[0,0,80,20],"children":[],"label":"Draft",
         "labeledBy":4,"error":"Required"},
        {"id":2,"role":"textArea","bounds":[0,20,80,40],"children":[],"label":"Notes","labeledBy":4},
        {"id":3,"role":"textField","bounds":[0,40,80,60],"children":[],"label":"City","labeledBy":4},
        {"id":4,"role":"\(role)","bounds":[0,60,80,80],"children":[],"value":"Draft","label":"Notes"}]}
      """
    let snapshot = try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
    #expect(snapshot.nodes.allSatisfy { $0.labeledBy == nil })
    #expect(snapshot.nodes.map(\.label) == [nil, nil, "City", "Notes"])
    #expect(snapshot.nodes.last?.value == "Draft")
    var navigation = GuestAccessibilityNavigation()
    for node in snapshot.nodes { navigation.append(node) }
    #expect(navigation.search(.textField, from: nil, backwards: false, filter: "Draft") == nil)
    #expect(navigation.search(.formError, from: nil, backwards: false, filter: "")?.label == "Required")
  }

  @Test(arguments: ["text", "textField", "textArea"])
  func characterRangesIncludeEveryUTF16UnitInEachCharacter(role: String) throws {
    let sample = "x📖e\u{301}👩🏽‍💻🇦🇺🇮🇹✌️\r\nz"
    let escaped = sample.replacingOccurrences(of: "\r\n", with: #"\r\n"#)
    let item = try node(#""role":"\#(role)","value":"\#(escaped)","truncated":true"#)
    var start = 0
    for character in sample {
      let expected = NSRange(location: start, length: character.utf16.count)
      for index in start..<NSMaxRange(expected) {
        #expect(item.characterRange(at: index) == expected)
      }
      start = NSMaxRange(expected)
    }
    for index in [Int.min, -1, start, start + 1, NSNotFound] {
      #expect(item.characterRange(at: index) == nil)
    }
  }

  @Test func characterRangesUseOnlyAvailableText() throws {
    let label = try node(#""role":"text","label":"📖""#)
    #expect(label.characterRange(at: 1) == NSRange(location: 0, length: 2))
    let password = try node(#""role":"textField","password":true,"value":"••""#)
    #expect(password.characterRange(at: 1) == NSRange(location: 1, length: 1))
    for fields in [
      #""role":"textField","label":"Name","hint":"Enter name""#,
      #""role":"textArea","value":"""#,
      #""role":"button","label":"Go""#,
    ] {
      let item = try node(fields)
      #expect(item.characterRange(at: 0) == nil)
    }
  }

  @Test func keepsTheFullErrorAndTooltipInHelp() throws {
    let field = try node(
      #""role":"textField","roleDescription":"Code","error":"Too short","help":"Too short. Enter four digits""#)
    #expect(field.spokenRole == "Code" && field.role == .textField)
    #expect(field.spokenError == "Too short" && field.accessibilityHelp == "Too short. Enter four digits")
    let repeated = try node(#""role":"textArea","error":"Required","help":"Required""#)
    #expect(repeated.accessibilityHelp == "Required")
    let other = try node(#""role":"textField","error":"Bad","help":"Badger","roleDescription":" ""#)
    #expect(other.spokenRole == nil && other.accessibilityHelp == "Bad. Badger")
    let secret = try node(
      #""role":"textField","password":true,"error":"secret","help":"secret","roleDescription":"private""#)
    #expect(secret.fieldError == nil && secret.spokenRole == nil && secret.accessibilityHelp == nil)
  }

  @Test func shortensSpokenErrorsAtCharacterBoundaries() throws {
    let prefix = String(repeating: "👋🏽", count: 199)
    let exact = try node(#""role":"textArea","error":"\#(prefix)x""#)
    #expect(exact.spokenError == prefix + "x")
    let long = try node(#""role":"textArea","error":"\#(prefix)xy","truncated":true"#)
    #expect(long.spokenError == prefix + "…")
    #expect(long.accessibilityHelp == "Some content was omitted. " + prefix + "xy")
  }

  @Test func validatesInlineLinksInUTF16WithoutSplittingCharacters() throws {
    let text = try node("""
      "role":"text","value":"📖 A👋🏽é!",
      "actions":[{"id":1,"label":"wave"},{"id":2,"label":"Pin"}],
      "links":[{"start":3,"end":8,"action":1},{"start":1,"end":2,"action":1},
               {"start":4,"end":6,"action":1},{"start":8,"end":9,"action":1},
               {"start":8,"end":8,"action":1},{"start":7,"end":1,"action":1},
               {"start":-1,"end":3,"action":1},{"start":1,"end":\(Int.max),"action":1},
               {"start":0,"end":2,"action":3}]
      """)
    let actions = GuestAccessibilityActions(text)
    #expect(actions.links.map(\.text) == ["📖", "A👋🏽", "👋🏽", "é"])
    #expect(actions.links.map(\.range) == [
      NSRange(location: 0, length: 2), NSRange(location: 3, length: 5),
      NSRange(location: 4, length: 4), NSRange(location: 8, length: 2),
    ])
    #expect(actions.menu.map(\.name) == ["Pin"])
    #expect(actions.menuLinks == actions.links)
    #expect(!actions.incomplete)
    let old = try node(#""role":"text","actions":[{"id":1,"label":"Open"}]"#)
    #expect(GuestAccessibilityActions(old).menu.map(\.name) == ["Open"])
    let secret = try node("""
      "role":"textField","password":true,"value":"••","actions":[{"id":1,"label":"Secret"}],
      "links":[{"start":0,"end":1,"action":1}]
      """)
    #expect(GuestAccessibilityActions(secret).links.isEmpty)
    #expect(GuestAccessibilityActions(secret).menu.isEmpty)
    #expect(GuestAccessibilityActions(secret).menuLinks.isEmpty)
  }

  @Test(arguments: [
    "👩‍💻", "🇦🇺", "1\u{FE0F}\u{20E3}", "✈\u{FE0F}", "\u{1100}\u{1161}\u{11A8}", "\r\n",
  ])
  func widensEitherEndpointToTheWholeCharacter(_ character: String) throws {
    try #require(character.count == 1)
    let value = String(decoding: try JSONEncoder().encode("a" + character + "b"), as: UTF8.self)
    let width = character.utf16.count
    for offset in 1..<width {
      let text = try node("""
        "role":"text","value":\(value),
        "links":[{"start":0,"end":\(1 + offset),"action":1},
                 {"start":\(1 + offset),"end":\(2 + width),"action":2}],
        "actions":[{"id":1,"label":"prefix"},{"id":2,"label":"suffix"}]
        """)
      let offered = GuestAccessibilityActions(text)
      #expect(offered.links.map(\.text) == ["a" + character, character + "b"])
      #expect(offered.links.map(\.range) == [
        NSRange(location: 0, length: 1 + width), NSRange(location: 1, length: 1 + width),
      ])
      #expect(offered.links.map(\.action) == [
        .custom(id: 1, label: "prefix"), .custom(id: 2, label: "suffix"),
      ])
      #expect(offered.menuLinks == offered.links && !offered.incomplete)
    }
  }

  @Test func onlyNonemptySpansInsideACharacterWiden() throws {
    let text = try node("""
      "role":"text","value":"👩‍💻",
      "links":[{"start":2,"end":3,"action":1},{"start":2,"end":2,"action":2},
               {"start":3,"end":2,"action":3},{"start":0,"end":6,"action":4}],
      "actions":[{"id":1},{"id":2},{"id":3},{"id":4}]
      """)
    let offered = GuestAccessibilityActions(text)
    #expect(offered.links.map(\.text) == ["👩‍💻"])
    #expect(offered.links.first?.action == .custom(id: 1, label: ""))
    #expect(offered.menuLinks == offered.links && offered.menu.isEmpty)
  }

  @Test(arguments: [4094, 4095])
  func checksLengthAgainAfterWidening(_ count: Int) throws {
    let prefix = String(repeating: "x", count: count)
    let text = try node("""
      "role":"text","value":"\(prefix)📖!",
      "links":[{"start":0,"end":\(count + 1),"action":1}],
      "actions":[{"id":1,"label":"Book"}]
      """)
    let result = GuestAccessibilityActions(text)
    if count == 4094 {
      #expect(result.links.first?.text == prefix + "📖")
      #expect(result.links.first?.range.length == 4096 && !result.incomplete)
    } else {
      #expect(result.links.isEmpty && result.menuLinks.isEmpty && result.incomplete)
    }
  }

  @Test(arguments: [9_000, 16_384])
  func offersALinkNearTheStartOfALongText(_ length: Int) throws {
    let start = "Read the Terms first. "
    let value = start + String(repeating: "x", count: length - start.utf16.count)
    let text = try node("""
      "role":"text","value":"\(value)","links":[{"start":9,"end":14,"action":1}],
      "actions":[{"id":1,"label":"Terms"},{"id":2,"label":"Save"}]
      """)
    let offered = GuestAccessibilityActions(text)
    #expect(text.value == value && text.truncated != true)
    #expect(offered.links.map(\.text) == ["Terms"])
    #expect(offered.menuLinks == offered.links)
    #expect(offered.menu.map(\.name) == ["Save"] && !offered.incomplete)
  }

  @Test func keepsLinksAfterACharacterThatIsTooLong() throws {
    // Two bytes for each mark fill the 16 KiB that one string can hold.
    let character = "a" + String(repeating: "\u{301}", count: 8_180)
    let end = character.utf16.count
    let inside = (1...1000).map { #"{"start":\#($0),"end":\#($0 + 1),"action":1}"# }
    let text = try node("""
      "role":"text","value":"\(character) Terms",
      "links":[\(inside.joined(separator: ",")),{"start":\(end + 1),"end":\(end + 6),"action":2}],
      "actions":[{"id":1,"label":"Inside"},{"id":2,"label":"Terms"}]
      """)
    let offered = GuestAccessibilityActions(text)
    #expect(offered.links.map(\.text) == ["Terms"] && offered.incomplete)
  }

  /// Count the characters visited, because a time would depend on the machine. The count sees only
  /// what the search reports. It cannot see code that asks the string for a boundary elsewhere.
  @Test(arguments: ["", "x", "xy"], [1, 1_023])
  func walksTheTextOnceHoweverManySpansItHas(before: String, count: Int) throws {
    let character = "a" + String(repeating: "\u{301}", count: 8_180)
    let start = before.utf16.count
    let end = start + character.utf16.count
    // Up to the character, across its start, and from inside it.
    let spans = (0..<count).map {
      #"{"start":\#($0 % (start + 1)),"end":\#(start + 1 + $0),"action":1}"#
    }
    let text = try node("""
      "role":"text","value":"\(before)\(character) Terms",
      "links":[\(spans.joined(separator: ",")),{"start":\(end + 1),"end":\(end + 6),"action":2}],
      "actions":[{"id":1,"label":"Across"},{"id":2,"label":"Terms"}]
      """)
    var visited = 0
    let offered = GuestAccessibilityActions(text) { visited += $0 }
    #expect(offered.links.map(\.text) == ["Terms"] && offered.incomplete)
    #expect(visited == text.value?.utf16.count)
  }

  @Test func skipsThousandsOfSpansInsideOneOversizedCharacter() throws {
    let character = "a" + String(repeating: "\u{301}", count: 16_384)
    let spans = (1...4096).map {
      #"{"start":\#($0),"end":\#($0 + 1),"action":1}"#
    }.joined(separator: ",")
    let end = character.utf16.count
    let text = try node("""
      "role":"text","value":"\(character)!",
      "links":[\(spans),{"start":\(end),"end":\(end + 1),"action":2}],
      "actions":[{"id":1,"label":"Inside"},{"id":2,"label":"After"}]
      """)
    let offered = GuestAccessibilityActions(text)
    #expect(offered.incomplete && offered.links.isEmpty && offered.menuLinks.isEmpty)
    #expect(offered.menu.isEmpty)
  }

  @Test(arguments: [1024, 1025])
  func countsRejectedSpansBeforeSorting(count: Int) throws {
    let invalid = #"{"start":2,"end":2,"action":1}"#
    var spans = Array(repeating: invalid, count: 1023)
    spans.append(#"{"start":1,"end":2,"action":1}"#)
    if count > 1024 { spans.append(#"{"start":0,"end":1,"action":2}"#) }
    let text = try node("""
      "role":"text","value":"ab","links":[\(spans.joined(separator: ","))],
      "actions":[{"id":1},{"id":2}]
      """)
    let offered = GuestAccessibilityActions(text)
    #expect(offered.incomplete == (count > 1024))
    #expect(offered.links.map(\.text) == ["b"])
    #expect(offered.menuLinks == offered.links)
  }

  private func overflowingLinks() throws -> GuestAccessibilityActions {
    let rejected = String(repeating: #"{"start":0,"end":0,"action":1},"#, count: 1024)
    let text = try node("""
      "role":"text","value":"ab","links":[\(rejected){"start":0,"end":1,"action":2}],
      "actions":["expand",{"id":1},{"id":2,"label":"Omitted link"},
                 {"id":33554432,"label":"Save"},{"id":-1,"label":"Share"}]
      """)
    return GuestAccessibilityActions(text)
  }

  @Test func keepsAppActionsAndNamedCommandsAfterSpanOverflow() throws {
    let offered = try overflowingLinks()
    #expect(offered.menu.map(\.name) == ["Expand", "Save", "Share"])
  }

  @Test func omittedLinkDoesNotReturnAsACustomAction() throws {
    let offered = try overflowingLinks()
    #expect(offered.links.isEmpty && offered.menuLinks.isEmpty && offered.incomplete)
    #expect(!offered.menu.contains { $0.action == .custom(id: 2, label: "Omitted link") })
  }

  @Test(arguments: [(64, 1), (65, 65), (25_171, 25_171 - 64)])
  func boundsLinksInReadingOrder(count: Int, firstMenuID: Int) throws {
    let ids = (1...count).reversed()
    let actions = ids.map { #"{"id":\#($0),"label":"x"}"# }.joined(separator: ",")
    let links = ids.map {
      let start = min(64, $0 - 1)
      return #"{"start":\#(start),"end":\#(start + 1),"action":\#($0)}"#
    }.joined(separator: ",")
    let value = String(repeating: "x", count: 65)
    let text = try node("""
      "role":"text","value":"\(value)","links":[\(links)],"actions":[\(actions)]
      """)
    let offered = GuestAccessibilityActions(text)
    // In the large reversed list, every span in the input prefix starts at 64.
    let locations = count > 1024 ? Array(repeating: 64, count: 64) : Array(0..<64)
    #expect(offered.links.map(\.range.location) == locations)
    #expect(offered.incomplete == (count > 64))
    #expect(offered.menuLinks.count == 64 && text.value == value)
    #expect(offered.menuLinks.first?.action == .custom(id: firstMenuID, label: "x"))
  }

  @Test func aSingleFullTextSpanStaysInTheMenuWithoutAChild() throws {
    let text = try node("""
      "role":"text","value":"Help","links":[{"start":0,"end":4,"action":1}],
      "actions":[{"id":1,"label":"Help"}]
      """)
    let result = GuestAccessibilityActions(text)
    #expect(result.links.isEmpty && !result.incomplete)
    #expect(result.menuLinks.map(\.text) == ["Help"])
  }

  @Test func skipsOversizedSpansBeforeCopyingText() throws {
    let emoji = String(repeating: "😀", count: 2048)
    let text = try node("""
      "role":"text","value":"\(emoji)x",
      "links":[{"start":0,"end":4097,"action":1},{"start":0,"end":4096,"action":2}],
      "actions":[{"id":1,"label":"Long"},{"id":2,"label":"Exact"}]
      """)
    let offered = GuestAccessibilityActions(text)
    #expect(offered.incomplete && offered.links.map(\.text) == [emoji])
    #expect(offered.menuLinks == offered.links)
    #expect(offered.menu.isEmpty)
  }

  @Test func sharesMenuSlotsBetweenCommandsAndOverflowLinks() throws {
    let links = (1...66).map { #"{"start":0,"end":1,"action":\#($0)}"# }.joined(separator: ",")
    let actions = (1...66).map { #"{"id":\#($0),"label":"x"}"# }.joined(separator: ",")
    let node = try node("""
      "role":"text","value":"xy","links":[\(links)],
      "actions":[\(actions),{"id":90,"label":"Save"},"expand"]
      """)
    let result = GuestAccessibilityActions(node)
    #expect(result.menu.map(\.name) == ["Expand", "Save"])
    #expect(result.menuLinks.count == 62)
    #expect(result.menuLinks.prefix(3).map(\.action) == [
      .custom(id: 65, label: "x"), .custom(id: 66, label: "x"), .custom(id: 1, label: "x"),
    ])
  }

  @Test func reservesStandardCommandsBeforeCappingTheMenu() throws {
    let apps = (1...200).map { #"{"id":\#($0),"label":"Action \#($0)"}"# }.joined(separator: ",")
    let control = try node("""
      "role":"button","actions":["click","expand",\(apps),"collapse","dismiss",
       "scrollDown","increment","decrement","expand"]
      """)
    let offered = GuestAccessibilityActions(control)
    #expect(offered.menu.count == 64 && offered.incomplete)
    #expect(offered.menu.prefix(5).map(\.name) == ["Expand", "Collapse", "Dismiss", "Scroll down", "Action 1"])
    #expect(offered.menu.last?.name == "Action 60")
  }

  @Test func acceptsOlderGuestsWithoutNodeMetadata() throws {
    let old = try node(#""role":"heading","value":"Inbox""#)
    #expect(old.role == .heading)
    #expect(old.error == nil)
    #expect(old.roleDescription == nil)
    #expect(old.labeledBy == nil)
    #expect(old.links == nil)
    #expect(old.heading == nil)
    #expect(old.paneTitle == nil)
    #expect(old.containerTitle == nil)
    #expect(old.truncated == nil)
    var navigation = GuestAccessibilityNavigation()
    navigation.append(old)
    #expect(!navigation.hasHeadings)
    #expect(!navigation.hasLandmarks)
  }

  @Test func keepsTruncationOutOfTheValueAndBlocksBothEdits() throws {
    let partial = try node(
      #""role":"textArea","value":"Prefix","help":"Notes","truncated":true"#)
    #expect(partial.value == "Prefix")
    #expect(partial.accessibilityHelp == "Some content was omitted. Notes")
    for cut in [false, true] {
      #expect(!partial.permits(.named("setText"), snapshotTruncated: cut))
      #expect(!partial.permits(.named("setSelection"), snapshotTruncated: cut))
      #expect(partial.permits(.named("focus"), snapshotTruncated: cut))
    }
    let old = try node(#""role":"textField","hint":"Name""#)
    #expect(old.accessibilityHelp == nil)
    #expect(!old.permits(.named("setText"), snapshotTruncated: true))
    #expect(old.permits(.named("setSelection"), snapshotTruncated: true))
    #expect(old.permits(.named("setText"), snapshotTruncated: false))
    let text = try node(#""role":"text","value":"Prefix","truncated":true"#)
    #expect(text.accessibilityHelp == "Some content was omitted.")
    #expect(!text.permits(.named("setSelection"), snapshotTruncated: false))
  }

  @Test func headingSearchKeepsReadingOrderAndStopsAtTheEnds() throws {
    let json = """
      {"seq":1,"roots":[1,2,3,4,5],"truncated":false,"nodes":[
        {"id":1,"role":"heading","bounds":[0,0,80,20],"children":[],"value":"Inbox"},
        {"id":2,"role":"group","bounds":[0,20,80,40],"children":[]},
        {"id":3,"role":"button","bounds":[0,40,80,60],"children":[],"heading":true,"label":"Café"},
        {"id":4,"role":"textField","bounds":[0,60,80,80],"children":[],"heading":true,"value":"Edit"},
        {"id":5,"role":"textField","bounds":[0,80,80,100],"children":[],"heading":true,
         "password":true,"label":"Secret","value":"••"}]}
      """
    let snapshot = try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
    var navigation = GuestAccessibilityNavigation()
    for node in snapshot.nodes { navigation.append(node) }
    #expect(navigation.hasHeadings)
    #expect(navigation.search(.heading, from: nil, backwards: false, filter: "")?.label == "Inbox")
    #expect(navigation.search(.heading, from: 2, backwards: false, filter: "")?.id == 3)
    let unnamed = try #require(navigation.search(.heading, from: nil, backwards: true, filter: ""))
    #expect(unnamed.id == 4)
    #expect(unnamed.label == nil)
    #expect(navigation.search(.heading, from: 4, backwards: true, filter: "")?.label == "Café")
    #expect(navigation.search(.heading, from: 3, backwards: true, filter: "")?.id == 1)
    #expect(navigation.search(.heading, from: nil, backwards: false, filter: "CAF")?.id == 3)
    #expect(navigation.search(.heading, from: 4, backwards: false, filter: "") == nil)
    #expect(navigation.search(.heading, from: 100, backwards: false, filter: "") == nil)
  }

  @Test func landmarksUseDistinctTitlesAndExcludePasswords() throws {
    let titled = try node(
      #""role":"group","label":"Other","paneTitle":"Mail","containerTitle":"Inbox""#)
    var navigation = GuestAccessibilityNavigation()
    navigation.append(titled)
    #expect(navigation.hasLandmarks)
    #expect(!navigation.hasHeadings)
    #expect(navigation.search(.landmark, from: nil, backwards: false, filter: "in")?.label
      == "Mail, Inbox")
    #expect(navigation.search(.landmark, from: nil, backwards: false, filter: "Other") == nil)
    #expect(navigation.search(.landmark, from: 1, backwards: false, filter: "") == nil)
    #expect(titled.label == "Other")
    for fields in [
      #""role":"group","paneTitle":"Mail""#,
      #""role":"group","containerTitle":"Mail""#,
      #""role":"group","paneTitle":"Mail","containerTitle":"Mail""#,
    ] {
      var single = GuestAccessibilityNavigation()
      single.append(try node(fields))
      #expect(single.search(.landmark, from: nil, backwards: true, filter: "")?.label == "Mail")
    }
    var hidden = GuestAccessibilityNavigation()
    hidden.append(try node(
      #""role":"textField","password":true,"paneTitle":"Private","containerTitle":"Hidden""#))
    #expect(!hidden.hasLandmarks)
  }

  @Test func formErrorsFollowReadingOrderAndSearchOnlyTheSpokenLabel() throws {
    var navigation = GuestAccessibilityNavigation()
    navigation.append(try node(
      #""role":"textField","label":"Postal code","hint":"ZIP","value":"123","error":"Too short""#))
    navigation.append(try node(#""role":"text","error":"Ignore""#, id: 2))
    navigation.append(try node(
      #""role":"textArea","label":" ","hint":"Address","error":"Required","truncated":true"#, id: 3))
    navigation.append(try node(#""role":"textField","value":"Draft","error":"Try again""#, id: 4))
    #expect(navigation.hasFormErrors && !navigation.isEmpty)
    #expect(navigation.search(.formError, from: nil, backwards: false, filter: "")?.label
      == "Postal code, Too short")
    #expect(navigation.search(.formError, from: 1, backwards: false, filter: "")?.label
      == "Address, Required. Some content was omitted.")
    #expect(navigation.search(.formError, from: nil, backwards: true, filter: "")?.label == "Try again")
    #expect(navigation.search(.formError, from: 2, backwards: true, filter: "short")?.id == 1)
    #expect(navigation.search(.formError, from: nil, backwards: false, filter: "ADDRESS")?.id == 3)
    #expect(navigation.search(.formError, from: 4, backwards: false, filter: "") == nil)
    for filter in ["123", "ZIP", "Draft", "Ignore"] {
      #expect(navigation.search(.formError, from: nil, backwards: false, filter: filter) == nil)
    }
  }

  @Test func formErrorsSkipPasswordsBlankErrorsAndOlderFieldsWithOnlyHelp() throws {
    var navigation = GuestAccessibilityNavigation()
    navigation.append(try node(#""role":"textField","password":true,"error":"Invalid password""#))
    navigation.append(try node(#""role":"textArea","error":"  ""#, id: 2))
    navigation.append(try node(#""role":"textField","help":"Required""#, id: 3))
    #expect(!navigation.hasFormErrors)
    #expect(navigation.search(.formError, from: nil, backwards: false, filter: "") == nil)
  }

  @Test func nativeFieldSearchUsesNamesAndHintsWithoutSearchingTypedValues() throws {
    var navigation = GuestAccessibilityNavigation()
    navigation.append(try node(#""role":"textField","label":"Email","value":"draft""#))
    navigation.append(try node(#""role":"textField","label":"Secret","password":true"#, id: 2))
    navigation.append(try node(#""role":"textField","label":"Web""#, id: 3), inWebArea: true)
    navigation.append(try node(
      #""role":"textArea","label":" ","hint":"Résumé","truncated":true"#, id: 4))
    navigation.append(try node(#""role":"textField","value":"Private""#, id: 5))
    #expect(navigation.hasTextFields && !navigation.hasLinks)
    #expect(navigation.search(.textField, from: nil, backwards: false, filter: "")?.label == "Email")
    #expect(navigation.search(.textField, from: 1, backwards: false, filter: "")?.label
      == "Résumé. Some content was omitted.")
    #expect(navigation.search(.textField, from: 5, backwards: true, filter: "RÉ")?.id == 4)
    let unnamed = try #require(navigation.search(.textField, from: nil, backwards: true, filter: ""))
    #expect(unnamed.id == 5 && unnamed.label == nil)
    for filter in ["Private", "draft", "Secret", "Web"] {
      #expect(navigation.search(.textField, from: nil, backwards: false, filter: filter) == nil)
    }
  }

  @Test func linksFollowTheControlsAndVisibleSpanChildrenInBothDirections() throws {
    var navigation = GuestAccessibilityNavigation()
    let text = try node("""
      "role":"text","value":"Go home or back",
      "links":[{"start":11,"end":15,"action":2},{"start":3,"end":7,"action":1}],
      "actions":[{"id":1,"label":"home"},{"id":2,"label":"back"}]
      """)
    navigation.append(text)
    navigation.append(try node(#""role":"link","label":"First""#, id: 2))
    navigation.appendInlineLinks(of: text, links: GuestAccessibilityActions(text).links)
    navigation.append(try node(#""role":"link","label":"Web""#, id: 3), inWebArea: true)
    navigation.append(try node(#""role":"link","value":"Last","truncated":true"#, id: 4))
    #expect(navigation.hasLinks && !navigation.hasTextFields)
    func link(_ id: Int?, _ index: Int? = nil, backwards: Bool = false, filter: String = "")
      -> GuestAccessibilityNavigation.Item?
    {
      navigation.search(.link, from: id, inlineIndex: index, backwards: backwards, filter: filter)
    }
    #expect(link(nil)?.label == "First")
    #expect(link(1)?.label == "First")
    #expect(link(2)?.inlineIndex == 0)
    #expect(link(1, 0)?.label == "back")
    #expect(link(1, 1)?.label == "Last. Some content was omitted.")
    #expect(link(4) == nil)
    #expect(link(4, backwards: true)?.inlineIndex == 1)
    #expect(link(1, 1, backwards: true)?.label == "home")
    #expect(link(1, 0, backwards: true)?.id == 2)
    #expect(link(2, backwards: true) == nil)
    #expect(link(nil, filter: "BACK")?.inlineIndex == 1)
    #expect(link(99) == nil)
    #expect(link(1, 2) == nil)
  }

  @Test func inlineSearchDoesNotPromoteEnteredTextOrMenuOnlyLinks() throws {
    var navigation = GuestAccessibilityNavigation()
    for (index, role) in ["textField", "textArea", "text"].enumerated() {
      let end = role == "text" ? 4 : 3
      let item = try node("""
        "role":"\(role)","value":"text","links":[{"start":0,"end":\(end),"action":1}],
        "actions":[{"id":1,"label":"action"}]
        """, id: index + 1)
      navigation.append(item)
      navigation.appendInlineLinks(of: item, links: GuestAccessibilityActions(item).links)
    }
    #expect(!navigation.hasLinks)
  }

  @Test func warnsInHeadingAndLandmarkRotorsWithoutChangingTheSourceStrings() throws {
    let button = try node(
      #""role":"button","heading":true,"label":"Open","paneTitle":"Mail","truncated":true"#)
    var navigation = GuestAccessibilityNavigation()
    navigation.append(button)
    let heading = navigation.search(.heading, from: nil, backwards: false, filter: "")
    let landmark = navigation.search(.landmark, from: nil, backwards: false, filter: "")
    #expect(heading?.label == "Open. Some content was omitted.")
    #expect(landmark?.label == "Mail. Some content was omitted.")
    #expect(button.label == "Open")
    #expect(button.paneTitle == "Mail")
  }

  @Test func onlyUnnamedGroupsBorrowTheirContainerTitle() throws {
    let group = try node(#""role":"group","containerTitle":"Inbox""#)
    #expect(group.displayLabel == "Inbox")
    let named = try node(#""role":"group","label":"Mail","containerTitle":"Inbox""#)
    #expect(named.displayLabel == "Mail")
    let secure = try node(#""role":"group","password":true,"containerTitle":"Hidden""#)
    #expect(secure.displayLabel == nil)
    let button = try node(#""role":"button","containerTitle":"Inbox""#)
    #expect(button.displayLabel == nil)
  }

  @Test func headingNamesStayWithinTheirOwnSubtree() throws {
    let json = """
      {"seq":1,"roots":[1,7,8],"truncated":false,"nodes":[
        {"id":1,"role":"group","bounds":[0,0,80,80],"children":[2,3,4,6],"heading":true},
        {"id":2,"role":"textField","bounds":[0,0,80,20],"children":[],"value":"Draft"},
        {"id":3,"role":"text","bounds":[0,20,80,40],"children":[],"password":true,"value":"••"},
        {"id":4,"role":"group","bounds":[0,40,80,60],"children":[5],"heading":true},
        {"id":5,"role":"text","bounds":[0,40,80,60],"children":[],"value":"Inbox","truncated":true},
        {"id":6,"role":"text","bounds":[0,60,80,80],"children":[],"value":"Later"},
        {"id":7,"role":"group","bounds":[0,80,80,100],"children":[99],"heading":true},
        {"id":8,"role":"text","bounds":[0,100,80,120],"children":[],"value":"Outside"}]}
      """
    let snapshot = try JSONDecoder().decode(GuestAccessibilitySnapshot.self, from: Data(json.utf8))
    var navigation = GuestAccessibilityNavigation()
    for (node, depth) in zip(snapshot.nodes, [0, 1, 1, 1, 2, 1, 0, 0]) {
      navigation.append(node, depth: depth)
    }
    let first = try #require(navigation.search(.heading, from: nil, backwards: false, filter: "inbox"))
    #expect(first.id == 1)
    #expect(first.label == "Inbox. Some content was omitted.")
    let nested = try #require(navigation.search(.heading, from: 7, backwards: true, filter: ""))
    #expect(nested.id == 4)
    #expect(nested.label == first.label)
    let empty = try #require(navigation.search(.heading, from: 4, backwards: false, filter: ""))
    #expect(empty.id == 7)
    #expect(empty.label == nil)
  }
}
