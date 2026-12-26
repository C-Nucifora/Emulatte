import Foundation
import Testing

@testable import PlayerCore

struct AndroidStorageTests {
  // Android 17 FileUtils.roundStorageSize, including the jump from 512 to 1000.
  private func rounded(_ bytes: Int64) -> Int64 {
    var value: Int64 = 1
    var scale: Int64 = 1
    while value * scale < bytes {
      value *= 2
      if value > 512 {
        scale *= 1000
        value = 1
      }
    }
    return value * scale
  }

  @Test func theChooserUsesAndroidTotalsAndFinderUnits() {
    #expect(AndroidStorage.suggestedGB == 64)
    #expect(AndroidStorage.choicesGB == [16, 32, 64, 128, 256, 512])
    for choice in AndroidStorage.choicesGB {
      let bytes = Int64(choice) * 1_000_000_000
      #expect(AndroidStorage.label(choice) == bytes.formatted(.byteCount(style: .file)))
    }
    for other in [Int.min, 0, 1, 8, 17, 96, 1024, Int.max] {
      #expect(throws: PlayerError.self) { try AndroidStorage(totalGB: other, systemBytes: nil) }
    }
  }

  @Test(arguments: AndroidStorage.choicesGB)
  func aNewDiskFitsTheRequestedTotal(gb: Int) throws {
    let target = Int64(gb) * 1_000_000_000
    for system: Int64 in [1_177_878_528, 1_180_057_600, 2_000_000_000] {
      let plan = try AndroidStorage(totalGB: gb, systemBytes: system)
      let bytes = plan.dataGiB << 30
      #expect(plan.diagnostic == nil)
      let updated = system + 1_000_000_000
      #expect(bytes + updated <= target)
      #expect(bytes + updated + (1 << 30) > target)
      #expect(rounded(bytes + system) == target)
      #expect(rounded(bytes + updated) == target)
      #expect(rounded(bytes + updated + (1 << 30)) > target)
      // The formatted filesystems can be smaller than their images.
      #expect(rounded(bytes) == target)
    }
  }

  @Test func missingOrUnusableMetadataStillAllowsADeveloperBoot() throws {
    for size: Int64? in [nil, -1, 0, Int64.max, 64_000_000_000] {
      let plan = try AndroidStorage(totalGB: 64, systemBytes: size)
      #expect(plan.dataGiB == 56)
      #expect(plan.diagnostic?.contains("2000000000 bytes") == true)
    }
    let measured = try AndroidStorage(totalGB: 64, systemBytes: 1_180_057_600)
    #expect(measured.dataGiB == 57)
    #expect(rounded((64 << 30) + 1_180_057_600) == 128_000_000_000)
  }
}
