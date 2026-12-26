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
}
