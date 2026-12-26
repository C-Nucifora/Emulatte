import Foundation
import Testing

@testable import PlayerCore
@testable import Emulatte

struct RuntimeLabelsTests {
  @Test func packagedAdviceNamesThePagesAndControlsInTheLibrary() {
    let page = RuntimeLabels.packaged
    #expect(RuntimeLabels.page == LibraryPage.runtime.rawValue)
    #expect(RuntimeLabels.localOnly.contains("Choose Local engine in Android Runtime"))
    #expect(page.chooseFiles.contains("In Android Runtime, click Choose… next to Android system files"))
    #expect(RuntimeLabels.report.contains("Help > Collect Diagnostics… in the library"))
    #expect(RuntimeLabels.memoryUnit == "MB")
    #expect(RuntimeLabels.footprint(4096 << 20) == "Android using 4096 MB")
    #expect(RuntimeLabels.memoryRange(maximum: 8192).contains("Memory to a number between 1 and 8192 MB"))
    #expect(RuntimeLabels.graphicsMemoryLimit.contains("Memory to 30,720 MB or less."))
    #expect(RuntimeLabels.setUpAnother == "Set Up Another Android…")
    #expect(RuntimeLabels.startFresh.contains("click Set Up Another Android… in Android Runtime"))
    #expect(RuntimeLabels.download == "Download Android")
    #expect(RuntimeLabels.chooseFolder == "Choose Android Folder…")
    #expect(RuntimeLabels.accessibility == "Android accessibility")
    let rows = [page.support, page.verification, page.graphics]
    #expect(rows == ["Android support", "Android verification", "Graphics"])
    for row in rows {
      #expect(page.restore(row) == "Click Use Built-in beside \(row) in Android Runtime.")
    }
  }

  @Test func packagedMessagesNeverSendPeopleToDevelopmentSettings() throws {
    let page = RuntimeLabels.packaged
    let signed = InstanceState.Boot.green(key: "current")
    var messages = [
      page.graphicsFailure, page.missingFolder, page.chooseFiles, RuntimeLabels.needsSetup,
      RuntimeLabels.incomplete, RuntimeLabels.cannotVerify, InstanceText.engineTooOld,
      UpdateText.goBackWarning, UpdateText.stage(.unidentified), UpdateText.stage(.otherRelease("")),
      UpdateText.notice(.unknownFailure), UpdateDecision.Refusal.developer.explanation,
      try #require(InstanceText.otherBoot(made: .orange, now: signed, canChooseKey: false)),
      try #require(InstanceText.otherBoot(made: .green(key: "old"), now: signed, canChooseKey: false)),
    ]
    for word in EngineRefusal.imageErrors.union(["no-key", "unknown"]) {
      let refusal = EngineRefusal(status: 78, subject: "verified boot", word: word)
      messages.append(try #require(BootFailure.message(refusal, wasRunning: false)))
      messages.append(UpdateText.explain(update: refusal))
      messages.append(UpdateText.notice(.cannotGoBack(refusal)))
    }
    for status: Int32 in [-1, 79, 81, 99] {
      let refusal = EngineRefusal(status: status)
      messages.append(UpdateText.notice(.ownMistake(refusal)))
      messages.append(UpdateText.explain(update: refusal))
      messages.append(UpdateText.notice(.cannotGoBack(refusal)))
    }
    let development = RuntimeLabels(development: true)
    let unavailable = [
      "in Runtime", "Emulatte Settings", "Report a Problem", "public key", "avbtool", "avo-vmm",
      development.support, development.graphics, development.systemFiles, "image folder", "Override…",
    ]
    for message in messages {
      for label in unavailable {
        #expect(!message.localizedCaseInsensitiveContains(label), "\(message)")
      }
      if message.contains("Help >") {
        #expect(message.contains("Help > \(RuntimeLabels.diagnostics) in the library"))
      }
    }
    #expect(UpdateText.goBackWarning.contains("under \(RuntimeLabels.accessibility) in \(RuntimeLabels.page)"))
  }

  @Test(arguments: [false, true])
  func startErrorsNameTheControlsShownInThisBuild(development: Bool) {
    let page = RuntimeLabels(development: development)
    let fields: [RuntimeLabels.Field: String] = [
      .newDisk: development ? "New data disk" : "Storage for apps and data",
      .cpus: "Virtual CPUs", .memory: "Memory", .displayWidth: "System display width",
      .displayHeight: "System display height", .refreshRate: "Refresh rate",
    ]
    for field in RuntimeLabels.Field.allCases {
      let label = page.label(field)
      #expect(fields[field] == label)
      #expect(page.invalidNumber(field) == "Enter a positive whole number for \(label).")
    }
    #expect(page.graphics == (development ? "GPU renderer" : "Graphics"))
    #expect(page.graphicsFailure.contains("Click Use Software next to \(page.graphics) in Android Runtime."))
    #expect(page.systemFiles == (development ? "Android images" : "Android system files"))
    #expect(page.missingFolder.contains("next to \(page.systemFiles) in Android Runtime"))
  }
}
