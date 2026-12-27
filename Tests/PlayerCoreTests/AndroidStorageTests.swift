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

  private func snapshot(_ line: String) throws -> InstanceSnapshot {
    InstanceSnapshot(
      folder: URL(filePath: "/Instances/Android"), record: InstanceRecord(name: "Android"),
      state: try InstanceState(line: line), engine: [], developerEngine: false)
  }

  @Test func onlyNewAndDisklessInstancesOfferTheStoragePicker() throws {
    let empty = try snapshot("state=none")
    #expect(AndroidStorage.disk(selected: nil, snapshot: nil, activity: .idle) == .new)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: empty, activity: .idle) == .new)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: empty, activity: .running) == .unavailable)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: nil, activity: .idle) == .unavailable)
    #expect(AndroidStorage.disk(selected: UUID(), snapshot: empty, activity: .idle) == .unavailable)
  }

  @Test func aFirstStartCannotOfferASecondDisk() throws {
    let empty = try snapshot("state=none")
    #expect(AndroidStorage.disk(selected: nil, snapshot: nil, activity: .starting) == .preparing)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: empty, activity: .starting) == .preparing)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: empty, activity: .checking) == .checking)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: nil, activity: .checking) == .checking)
    #expect(AndroidStorage.disk(selected: UUID(), snapshot: empty, activity: .checking) == .checking)
    #expect(AndroidStorage.disk(selected: empty.id, snapshot: nil, activity: .starting) == .unavailable)
  }

  @Test(arguments: [
    "state=confirmed current=1 boot=orange",
    "state=pending current=2 previous=1 attempts=0 boot=orange",
    "state=damaged reason=disks", "state=old-layout", "state=new-layout", "state=future",
  ])
  func aMissingSizeDoesNotOfferToResizeTheDisk(_ line: String) throws {
    let instance = try snapshot(line)
    #expect(AndroidStorage.disk(selected: instance.id, snapshot: instance, activity: .idle) == .unavailable)
  }

  @Test func capacityComesFromTheSelectedInstance() throws {
    let instance = try snapshot(InstanceStateTests.confirmed())
    for activity: AndroidStorage.Activity in [.idle, .checking, .starting, .running] {
      #expect(AndroidStorage.disk(selected: instance.id, snapshot: instance, activity: activity) == .capacity(64 << 30))
    }
    #expect(AndroidStorage.disk(selected: UUID(), snapshot: instance, activity: .idle) == .unavailable)
    #expect(AndroidStorage.disk(selected: nil, snapshot: instance, activity: .idle) == .new)
  }

  @Test(arguments: AndroidStorage.choicesGB)
  func bothEmptyDiskQuestionsNameTheChosenAndroidTotal(gb: Int) throws {
    let setup = try InstanceText.newInstance(storageGB: gb)
    #expect(setup.contains(AndroidStorage.label(gb)))
    #expect(setup.contains("keep their apps and data"))
    let message = try InstanceText.setAside(storageGB: gb)
    #expect(message.contains(AndroidStorage.label(gb)))
    #expect(message.contains("keeps your apps and data in the renamed folder"))
  }

  @Test func bothEmptyDiskQuestionsCheckTheSavedChoice() {
    for invalid in [0, 63, Int.max] {
      #expect(throws: PlayerError.self) { try InstanceText.newInstance(storageGB: invalid) }
      #expect(throws: PlayerError.self) { try InstanceText.setAside(storageGB: invalid) }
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
