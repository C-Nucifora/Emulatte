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
}
