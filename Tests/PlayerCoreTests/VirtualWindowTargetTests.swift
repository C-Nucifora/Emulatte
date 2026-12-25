import Testing

@testable import PlayerCore

struct VirtualWindowTargetTests {
  private typealias Target = VirtualWindowTarget
  private let notes = Target(package: "org.notes", activity: "org.notes.Main")
  private let edit = Target(package: "org.notes", activity: "editor.Entry$Compose")
  private let maps = Target(package: "org.maps", activity: "org.maps.Main")

  @Test func packageNeedsOneDistinctLauncher() throws {
    #expect(try Target.resolve(["org.notes"], from: [notes, notes, maps]) == [notes])
    #expect(throws: Target.Failure.ambiguous("org.notes")) {
      try Target.resolve(["org.notes"], from: [notes, edit])
    }
  }

  @Test func mixedSelectorsKeepOrderAndAllowDifferentActivitiesInOnePackage() throws {
    let tokens = ["org.notes/editor.Entry$Compose", "org.maps", "org.notes/org.notes.Main"]
    #expect(try Target.resolve(tokens, from: [notes, edit, maps]) == [edit, maps, notes])
  }

  @Test(arguments: ["org.unknown", "org.notes/org.maps.Main", "org.notes/org.notes.main"])
  func missingPairRejectsTheWholeRequest(token: String) {
    #expect(throws: Target.Failure.missing(token)) {
      try Target.resolve(["org.maps", token], from: [notes, maps])
    }
  }

  @Test(arguments: ["org.notes", "org.notes/org.notes.Main"])
  func repeatedComponentFailsEvenWhenSpelledDifferently(token: String) {
    #expect(throws: Target.Failure.duplicate(token)) {
      try Target.resolve(["org.notes", token], from: [notes])
    }
  }

  @Test func noRequests() {
    #expect(throws: Target.Failure.empty) { try Target.resolve([], from: [notes]) }
  }

  @Test func packageNameMatchesTheGuestBoundary() throws {
    let name = "org." + String(repeating: "a", count: 219)
    let launcher = Target(package: name, activity: "org.Main")
    #expect(try Target.resolve([name], from: [launcher]) == [launcher])
    #expect(throws: Target.Failure.malformed) { try Target.resolve([name + "a"], from: []) }
  }

  @Test(arguments: [
    "", "org", " org.notes", "org..notes", "org.1notes", "org.notes ", "/org.notes.Main",
    "org.notes/", "org.notes//org.notes.Main", "org.notes/Main", "org.notes/.Main",
    "org.notes/org.notes.Main/extra", "org.notes/org.notes.Main\n",
  ])
  func rejectsMalformedTokensAndShorthand(token: String) {
    #expect(throws: Target.Failure.malformed) { try Target.resolve([token], from: [notes]) }
  }

  @Test(arguments: ["", "org..Main", "org.1Main", "org.Main-", ".Main", "org.Main\u{0}"])
  func listingCannotAuthorizeMalformedActivities(activity: String) {
    let invalid = Target(package: notes.package, activity: activity)
    #expect(throws: Target.Failure.malformed) {
      try Target.resolve([notes.package], from: [invalid])
    }
  }

  @Test func androidDistinguishesCanonicallyEquivalentClassNames() throws {
    let first = Target(package: "org.notes", activity: "org.Café")
    let second = Target(package: "org.notes", activity: "org.Cafe\u{301}")
    let tokens = ["org.notes/org.Café", "org.notes/org.Cafe\u{301}"]
    #expect(throws: Target.Failure.missing(tokens[1])) {
      try Target.resolve([tokens[1]], from: [first])
    }
    #expect(try Target.resolve(tokens, from: [second, first]) == [first, second])
  }
}
