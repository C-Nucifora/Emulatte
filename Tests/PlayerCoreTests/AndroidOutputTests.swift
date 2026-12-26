import EngineClient
import Foundation
import Testing

@testable import PlayerCore

struct AndroidOutputTests {
  @Test func oversizedSoundUsesDefaultsUntilTheNextSave() throws {
    let id = UUID()
    let defaults = try #require(UserDefaults(suiteName: id.uuidString))
    defer { defaults.removePersistentDomain(forName: id.uuidString) }
    var data = Data(#"{"muted":true}"#.utf8)
    data.append(Data(repeating: 32, count: (64 << 10) - data.count))
    defaults.set(data, forKey: AndroidOutput.key(id))
    #expect(AndroidOutput.load(id, defaults: defaults).muted)
    data.append(32)
    defaults.set(data, forKey: AndroidOutput.key(id))
    #expect(AndroidOutput.load(id, defaults: defaults) == OutputLevel())
    #expect(defaults.data(forKey: AndroidOutput.key(id)) == data)
    AndroidOutput.save(OutputLevel(muted: true), for: id, defaults: defaults)
    #expect(AndroidOutput.load(id, defaults: defaults).muted)
  }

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

  @Test func onlyEnginesWithSpeakerControlsGetTheSavedLevel() throws {
    let id = UUID()
    let name = "output-\(id)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    func arguments(_ engine: Set<String>) -> [String] {
      RuntimeGates.bootOptions(for: id, engine: engine, cameraAuthorized: false, defaults: defaults).arguments
    }
    AndroidOutput.save(OutputLevel(gain: 0.5, muted: true), for: id, defaults: defaults)
    #expect(arguments(["microphone"]).isEmpty)
    #expect(arguments(["output-gain"]) == ["--output-gain", "0.5", "--output-muted"])
    AndroidOutput.save(OutputLevel(gain: 0), for: id, defaults: defaults)
    #expect(arguments(["output-gain"]) == ["--output-gain", "0.0"])
  }

  @Test(arguments: [#"{"muted":true}"#, #"{"gain":2,"muted":true}"#, #"{"gain":"bad","muted":true}"#])
  func aDamagedGainDoesNotUnmute(_ json: String) throws {
    let id = UUID()
    let name = "output-\(id)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(Data(json.utf8), forKey: AndroidOutput.key(id))
    #expect(AndroidOutput.load(id, defaults: defaults).arguments.contains("--output-muted"))
  }

  @Test func aDamagedMuteDoesNotDiscardTheGain() throws {
    let id = UUID()
    let name = "output-\(id)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(Data(#"{"gain":0.25,"muted":4}"#.utf8), forKey: AndroidOutput.key(id))
    #expect(AndroidOutput.load(id, defaults: defaults) == OutputLevel(gain: 0.25))
  }

  @Test func onlyAnExplicitRefusalRollsBackTheSavedChoice() throws {
    let id = UUID()
    let name = "output-\(id)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    var output = AndroidOutput(OutputLevel())
    output.select(.mute(!output.wanted.muted), for: id, defaults: defaults)
    #expect(AndroidOutput.load(id, defaults: defaults).muted)
    output.select(.mute(!output.wanted.muted), for: id, defaults: defaults)
    #expect(!AndroidOutput.load(id, defaults: defaults).muted)
    output.finish(.accepted, for: id, defaults: defaults)
    #expect(!AndroidOutput.load(id, defaults: defaults).muted)
    output.finish(.refused, for: id, defaults: defaults)
    #expect(AndroidOutput.load(id, defaults: defaults).muted)
    output.select(.volume(0.3), for: id, defaults: defaults)
    output.finish(.unknown, for: id, defaults: defaults)
    #expect(AndroidOutput.load(id, defaults: defaults) == OutputLevel(gain: 0.3, muted: true))
    output.refresh(OutputLevel(gain: 0.3, muted: true))
    #expect(output.selected == AndroidOutput.load(id, defaults: defaults))
  }

  @Test func readsEngineAnswers() {
    #expect(OutputLevel(reply: "gain=0.5 mute=on") == OutputLevel(gain: 0.5, muted: true))
    #expect(OutputLevel(reply: "gain=1 mute=off") == OutputLevel())
    #expect(OutputLevel(reply: "gain=-0 mute=off")?.gain.sign == .plus)
    let tiny = "0." + String(repeating: "0", count: 319) + "1"
    #expect(OutputLevel(reply: "gain=\(tiny) mute=on")?.gain == Double(tiny))
    for reply in ["", "gain=0", "gain=1 mute=yes", "gain=1 mute=on extra", "gain=nan mute=on",
                  "gain=-0.1 mute=off", "gain=1.1 mute=on", "gain=inf mute=off", "gain= mute=off",
                  "gain=0 gain=1", "volume=1 mute=off"] {
      #expect(OutputLevel(reply: reply) == nil)
    }
  }

  @Test func onlyTheLatestDragPositionFollowsThePendingCommand() {
    var output = AndroidOutput(OutputLevel())
    output.select(.volume(0.8))
    output.select(.volume(0.6))
    output.select(.volume(0.4))
    output.select(.volume(0.1))
    #expect(output.selected.gain == 0.1)
    output.finish(.accepted)
    #expect(output.acknowledged.gain == 0.8)
    output.finish(.accepted)
    #expect(output.acknowledged.gain == 0.1)
    #expect(output.next == nil)
  }

  @Test func failedChangesRestoreTheLastAnswer() {
    var output = AndroidOutput(OutputLevel())
    output.select(.volume(0.5))
    output.select(.volume(0.2))
    output.finish(.accepted)
    #expect(output.selected.gain == 0.2)
    output.finish(.refused)
    #expect(output.selected.gain == 0.5)
    output.select(.mute(true))
    #expect(!output.selected.muted)
    output.finish(.refused)
    #expect(output.selected == OutputLevel(gain: 0.5))
  }
}
