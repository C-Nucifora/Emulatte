import Foundation
import Testing

@testable import PlayerCore

struct GuestLinkTests {
  @Test func sharedCases() throws {
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Fixtures/links.tsv")
    let rows = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
    for (index, row) in rows.enumerated() where !row.hasPrefix("#") {
      let fields = row.split(separator: "\t").map(String.init)
      try #require(fields.count == 3)
      let web = GuestLink(fields[2])
      let app = GuestLink(fields[2], allowApps: true)
      #expect((web != nil) == (fields[0] == "web"), "Row \(index + 1)")
      #expect((app?.host ?? "-") == fields[1], "Row \(index + 1)")
    }
  }

  @Test func byteBoundaryAndControls() throws {
    let prefix = "https://site/"
    let exact = prefix + String(repeating: "x", count: 8192 - prefix.utf8.count - 2) + "é"
    #expect(GuestLink(exact)?.address == exact)
    #expect(GuestLink(exact + "x") == nil)
    for control in ["\u{0}", "\t", "\n", "\r", "\u{7f}", "\u{202e}"] {
      #expect(GuestLink(prefix + control) == nil)
    }
    #expect(GuestLink("https://BÜCHER.example/%2f?x=%2B#A")?.address == "https://xn--bcher-kva.example/%2f?x=%2B#A")
  }
}
