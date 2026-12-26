import Foundation
import Testing

@testable import PlayerCore

@Suite("Guest accessibility nodes")
struct GuestAccessibilityNodeTests {
  private func node(_ fields: String) throws -> GuestAccessibilityNode {
    let json = """
      {"id":1,"bounds":[0,0,80,20],"children":[],\(fields)}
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

  @Test func acceptsOlderGuestsWithoutNodeMetadata() throws {
    let old = try node(#""role":"heading","value":"Inbox""#)
    #expect(old.role == .heading)
    #expect(old.heading == nil)
    #expect(old.paneTitle == nil)
    #expect(old.containerTitle == nil)
    #expect(old.truncated == nil)
    var navigation = GuestAccessibilityNavigation()
    navigation.append(old)
    #expect(!navigation.hasHeadings)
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
    #expect(navigation.search(from: nil, backwards: false, filter: "")?.label == "Inbox")
    #expect(navigation.search(from: 2, backwards: false, filter: "")?.id == 3)
    #expect(navigation.search(from: nil, backwards: true, filter: "")?.label == "Café")
    #expect(navigation.search(from: 3, backwards: true, filter: "")?.id == 1)
    #expect(navigation.search(from: nil, backwards: false, filter: "CAF")?.id == 3)
    #expect(navigation.search(from: 3, backwards: false, filter: "") == nil)
    #expect(navigation.search(from: 100, backwards: false, filter: "") == nil)
  }
}
