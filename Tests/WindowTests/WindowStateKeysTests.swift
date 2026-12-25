import Foundation
import Testing

@testable import PlayerWindows

@Suite("Window state")
struct WindowStateKeysTests {
  @Test func existingLauncherDefaultsAndRestorationNamesStayReadable() {
    #expect(WindowStateKeys.usesGameControls == "usesGameControls")
    #expect(WindowStateKeys.legacyBindings == "touchBindings")
    #expect(WindowStateKeys.showsFrameRates == "showsFrameRates")
    #expect(WindowStateKeys.placement(for: "org.app/.Main") == "Display.org.app/.Main")
    #expect(WindowStateKeys.placement(for: "org.app/.Other") == "Display.org.app/.Other")
    #expect(WindowStateKeys.legacyFrame(for: "org.launcher") == "Display-org.launcher")
  }

  @Test func profilesAndDraftsFollowTheGivenSupportFolder() {
    let root = URL(filePath: "/example/Support", directoryHint: .isDirectory)
    #expect(WindowStateKeys.controls(in: root).path == "/example/Support/Controls")
    #expect(WindowStateKeys.drafts(in: root).path == "/example/Support/Controls/Drafts")
    #expect(WindowStateKeys.drafts(in: root).hasDirectoryPath)
  }
}
