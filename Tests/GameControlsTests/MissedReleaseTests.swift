import Testing

@testable import GameControls

@Suite("Releases that never arrived")
struct MissedReleaseTests {
  @Test func aKeyThatIsUpIsLetGo() {
    let missed = KeyOrder.missedReleases(of: [13, 0, 2], isSecureInputOn: false) { $0 == 13 }
    #expect(missed == [0, 2])
    #expect(KeyOrder.missedReleases(of: [13], isSecureInputOn: false) { _ in true }.isEmpty)
  }

  /// A password field that takes input must not stop someone who is walking in a game.
  @Test func secureInputSaysNothingAboutHeldKeys() {
    #expect(KeyOrder.missedReleases(of: [13], isSecureInputOn: true) { _ in false }.isEmpty)
    // The question counts again once secure input is off.
    let missed = KeyOrder.missedReleases(of: [13], isSecureInputOn: false) { _ in false }
    #expect(missed == [13])
  }
}
