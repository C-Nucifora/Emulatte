import EngineClient
import Foundation
import Testing

@testable import PlayerCore

struct AndroidOutputTests {
  @Test func choicesFollowTheInstanceUntilRemoval() throws {
    let first = UUID(), other = UUID()
    let name = "output-\(first)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let quiet = OutputLevel(gain: 0.2, muted: true)
    let loud = OutputLevel(gain: 0.9)
    AndroidOutput.save(quiet, for: first, defaults: defaults)
    AndroidOutput.save(loud, for: other, defaults: defaults)
    #expect(AndroidOutput.load(first, defaults: defaults) == quiet)
    try InstancePreferences.forget(first, defaults: defaults)
    #expect(defaults.object(forKey: AndroidOutput.key(first)) == nil)
    #expect(AndroidOutput.load(first, defaults: defaults) == OutputLevel())
    #expect(AndroidOutput.load(other, defaults: defaults) == loud)
  }

  @Test func onlyEnginesWithSpeakerControlsGetTheSavedLevel() {
    let id = UUID()
    defer { UserDefaults.standard.removeObject(forKey: AndroidOutput.key(id)) }
    func arguments(_ engine: Set<String>) -> [String] {
      RuntimeGates.bootOptions(for: id, engine: engine, cameraAuthorized: false).arguments
    }
    AndroidOutput.save(OutputLevel(gain: 0.5, muted: true), for: id)
    #expect(arguments(["microphone"]).isEmpty)
    #expect(arguments(["output-gain"]) == ["--output-gain", "0.5", "--output-muted"])
    AndroidOutput.save(OutputLevel(gain: 0), for: id)
    #expect(arguments(["output-gain"]) == ["--output-gain", "0.0"])
  }

  @Test func readsEngineAnswers() {
    #expect(OutputLevel(reply: "gain=0.5 mute=on") == OutputLevel(gain: 0.5, muted: true))
    #expect(OutputLevel(reply: "gain=1 mute=off") == OutputLevel())
    for reply in ["", "gain=0", "gain=1 mute=yes", "gain=1 mute=on extra", "gain=nan mute=on",
                  "gain=-0.1 mute=off", "gain=1.1 mute=on", "gain=inf mute=off", "gain= mute=off",
                  "gain=0 gain=1", "volume=1 mute=off"] {
      #expect(OutputLevel(reply: reply) == nil)
    }
  }

  @Test func failedChangesRestoreTheLastAnswer() {
    var output = AndroidOutput(OutputLevel())
    output.select(.volume(0.5))
    output.select(.volume(0.2))
    output.finish(succeeded: true)
    #expect(output.selected.gain == 0.2)
    output.finish(succeeded: false)
    #expect(output.selected.gain == 0.5)
    output.select(.mute(true))
    output.finish(succeeded: false)
    #expect(output.selected == OutputLevel(gain: 0.5))
  }
}
