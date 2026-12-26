import Testing

@testable import Emulatte

struct RuntimeLabelsTests {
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
