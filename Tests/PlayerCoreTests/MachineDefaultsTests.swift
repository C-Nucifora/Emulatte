import Testing

@testable import PlayerCore

@Suite("Numbers that follow this Mac")
struct MachineDefaultsTests {
  private func mac(cores: Int, gib: UInt64, maximum: Int? = 64) -> MachineDefaults {
    MachineDefaults(performanceCores: cores, maximumCPUs: maximum, memoryBytes: gib << 30)
  }

  @Test(arguments: [
    (4, UInt64(8), 4, 4096), (4, 16, 4, 4096), (6, 36, 6, 9216),
  ])
  func threeMacs(cores: Int, gib: UInt64, cpus: Int, memory: Int) {
    let result = mac(cores: cores, gib: gib)
    #expect(result.cpus == cpus)
    #expect(result.memoryMiB == memory)
  }

  @Test func processorsStayBetweenTheOldNumberAndTheHypervisorsMaximum() {
    #expect(mac(cores: 2, gib: 16).cpus == 4)
    #expect(mac(cores: 0, gib: 16).cpus == 4)
    #expect(mac(cores: 12, gib: 16, maximum: 8).cpus == 8)
    #expect(mac(cores: 12, gib: 16, maximum: nil).cpus == 4)
    // A hypervisor that allows fewer than the old number is still the limit.
    #expect(mac(cores: 12, gib: 16, maximum: 2).cpus == 2)
    #expect(mac(cores: 2, gib: 16, maximum: 3).cpus == 3)
  }

  @Test func memoryIsAWholeNumberOfGiBWithinItsBounds() {
    #expect(mac(cores: 4, gib: 4).memoryMiB == 4096)
    #expect(mac(cores: 4, gib: 18).memoryMiB == 4096)
    #expect(mac(cores: 4, gib: 22).memoryMiB == 5120)
    #expect(mac(cores: 4, gib: 64).memoryMiB == 16_384)
    #expect(mac(cores: 4, gib: 512).memoryMiB == 16_384)
  }

  /// Saved value, mark, and what a Mac that would give 6 makes of them.
  @Test(arguments: [
    (4, Bool?.none, 6, false),
    (8, Bool?.none, 8, true),
    (2, Bool?.none, 2, true),
    (4, true, 4, true),
    (8, false, 6, false),
  ])
  func onlyAnUnchosenNumberFollows(saved: Int, mark: Bool?, value: Int, chosen: Bool) {
    let result = MachineDefaults.saved(saved, chosen: mark, old: 4, mac: 6)
    #expect(result.value == value)
    #expect(result.chosen == chosen)
  }

  /// What is typed, what the number was, and what becomes of it on a Mac that would give 6.
  @Test(arguments: [
    ("6", 6, NumberEntry.accepted, 6), ("8", 6, .accepted, 8), ("", 8, .emptied, 6),
    ("68", 6, .accepted, 68), ("six", 8, .invalid, 8), ("0", 8, .invalid, 8),
    ("-2", 8, .invalid, 8),
  ])
  func aTypedNumber(text: String, before: Int, entry: NumberEntry, after: Int) {
    var value = before
    #expect(NumberEntry.apply(text, mac: 6, to: &value) == entry)
    #expect(value == after)
  }

  @Test func anEmptiedFieldThatCannotFollowIsInvalid() {
    var value = 60
    #expect(NumberEntry.apply("", mac: nil, to: &value) == .invalid)
    #expect(value == 60)
  }

  /// Whether it was emptied, text left unfinished, the number, and what the field shows on a Mac
  /// that would give 6.
  @Test(arguments: [
    (true, String?.none, 6, ""), (true, nil, 8, "8"), (false, nil, 6, "6"),
    (false, "six", 8, "six"), (true, "six", 8, "six"), (true, "six", 6, "six"),
  ])
  func whatTheFieldShows(emptied: Bool, unfinished: String?, value: Int, shown: String) {
    let text = NumberEntry.text(emptied: emptied, unfinished: unfinished, value: value, mac: 6) {
      "\($0)"
    }
    #expect(text == shown)
  }

  /// A field writes its own text back at times. Nothing is assigned then, so a choice that equals
  /// this Mac's number, as after a move from another Mac, keeps its mark.
  @Test func aFieldWritingItsOwnTextBackChangesNothing() {
    var value = 8
    #expect(NumberEntry.enter("8", shown: "8", mac: 8, to: &value) == nil)
    #expect(NumberEntry.enter("", shown: "", mac: 8, to: &value) == nil)
    #expect(value == 8)
    // Typed over another number, this Mac's own number is a new entry.
    var other = 6
    #expect(NumberEntry.enter("8", shown: "6", mac: 8, to: &other) == .accepted)
    #expect(other == 8)
  }

  @Test func aFieldThatCannotFollowIsNeverShownEmpty() {
    let text = NumberEntry.text(emptied: true, unfinished: nil, value: 60, mac: nil) { "\($0)" }
    #expect(text == "60")
  }

  @Test func theNoteSaysWhoseNumberItIs() {
    #expect(RuntimeLabels.origin(followsMac: true) == "Follows this Mac")
    #expect(RuntimeLabels.origin(followsMac: false) == "Set by you")
  }
}
