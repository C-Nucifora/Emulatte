import Foundation
import Testing

@testable import PlayerCore

struct GuestAppIdentityTests {
  @Test(arguments: [("Café", "Cafe\u{301}"), ("K", "\u{212A}")])
  func componentNamesUseExactUTF8(_ first: String, _ second: String) {
    let firstActivity = GuestApp(package: "org.notes", activity: "." + first, label: "Notes")
    let secondActivity = GuestApp(package: "org.notes", activity: "." + second, label: "Notes")
    let firstPackage = GuestApp(package: "org." + first, activity: "editor.Main", label: "Notes")
    let secondPackage = GuestApp(package: "org." + second, activity: "editor.Main", label: "Notes")

    #expect(firstActivity != secondActivity)
    #expect(firstPackage != secondPackage)
    let distinct = [secondActivity, secondPackage, firstActivity, firstPackage]
    #expect(Set(distinct).count == 4)
    #expect(Set(distinct.map(\.id)).count == 4)
    #expect(GuestApp.distinctComponents(in: distinct + distinct) == distinct)
  }

  @Test func shorthandUsesTheExpandedActivity() throws {
    let json = #"{"package":"org.notes","activity":".Main","label":"Notes"}"#
    let dotted = try JSONDecoder().decode(GuestApp.self, from: Data(json.utf8))
    let bare = GuestApp(package: "org.notes", activity: "Main", label: "Notes")
    let full = GuestApp(package: "org.notes", activity: "org.notes.Main", label: "Notes")

    #expect(dotted.id.text == "org.notes/org.notes.Main")
    #expect(Set([dotted, bare, full]).count == 1)
    #expect(GuestApp.distinctComponents(in: [dotted, bare, full]) == [full])
  }

  @Test func metadataChangesTheValueButInventoryKeepsTheFirstEntry() {
    func app(
      label: String = "Notes", category: Int = -1, versionName: String = "",
      versionCode: Int64 = 0, system: Bool? = nil
    ) -> GuestApp {
      GuestApp(
        package: "org.notes", activity: ".Main", label: label, category: category,
        versionName: versionName, versionCode: versionCode, system: system)
    }
    let first = app()
    let apps = [
      first, app(label: "Write"), app(category: 7), app(versionName: "2.1"),
      app(versionCode: 4_294_967_297), app(system: false), app(system: true),
    ]
    for changed in apps.dropFirst() { #expect(changed != first) }
    #expect(Set(apps).count == apps.count)
    #expect(GuestApp.distinctComponents(in: apps) == [first])

    let composed = app(label: "Café", versionName: "K")
    let decomposed = app(label: "Cafe\u{301}", versionName: "\u{212A}")
    #expect(composed == decomposed)
    #expect(composed.hashValue == decomposed.hashValue)
  }

  @Test func libraryOrderBreaksLabelTiesByExactComponent() {
    let first = GuestApp(package: "org.notes", activity: ".Cafe\u{301}", label: "Notes 2")
    let second = GuestApp(package: "org.notes", activity: ".Café", label: "Notes 2")
    let last = GuestApp(package: "org.notes", activity: ".Main", label: "Notes 10")
    let ordered = [first, second, last]

    #expect([last, second, first].sorted(by: GuestApp.inLibraryOrder) == ordered)
    #expect([first, last, second].sorted(by: GuestApp.inLibraryOrder) == ordered)
  }

  @Test func onlyTheVisibleComponentKeepsItsSelectionAfterRefresh() {
    let original = GuestApp(package: "org.notes", activity: ".Main", label: "Journal", category: 7)
    let updated = GuestApp(package: "org.notes", activity: "Main", label: "Board", category: 0)
    let sibling = GuestApp(package: "org.notes", activity: ".Editor", label: "Journal", category: 7)
    let id = original.id

    #expect(GuestApp.hiddenSelection(id, in: [], search: "") == id)
    #expect(GuestApp.hiddenSelection(id, in: [sibling], search: "") == id)
    #expect(GuestApp.hiddenSelection(id, in: [updated, sibling], search: "Journal") == id)
    #expect(GuestApp.hiddenSelection(id, in: [updated, sibling], search: "Productivity") == id)
    for search in ["", "BOar", "Notes", "ORG.notes", "games"] {
      #expect(GuestApp.hiddenSelection(id, in: [updated, sibling], search: search) == nil)
    }
  }

  @Test func transportPreservesComponentBytesAndOmitsTheDerivedID() throws {
    let app = GuestApp(
      package: "org.notes", activity: ".Cafe\u{301}", label: "Notes", category: 7,
      versionName: "2.1", versionCode: 4_294_967_297, system: false)
    let data = try JSONEncoder().encode(app)
    let fields = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(
      Set(fields.keys) == ["package", "activity", "label", "category", "versionName", "versionCode", "system"])
    let decoded = try JSONDecoder().decode(GuestApp.self, from: data)
    #expect(decoded == app)
    #expect(decoded.id.text.utf8.elementsEqual("org.notes/org.notes.Cafe\u{301}".utf8))
  }
}
