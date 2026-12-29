import EngineClient
import Foundation
import Testing

@testable import PlayerCore

struct AndroidOutputTests {
  // Model the preferences layer returning the previous write, without
  // depending on another test creating or removing a suite at the same time.
  private final class Defaults: UserDefaults {
    var values: [String: Data] = [:]
    var stale: Data?

    override func set(_ value: Any?, forKey key: String) { values[key] = value as? Data }
    override func data(forKey key: String) -> Data? { stale ?? values[key] }
    override func removeObject(forKey key: String) { values[key] = nil }
    override func synchronize() -> Bool { true }
  }

  private let defaults = Defaults()
  private let id = UUID()

  @Test func oversizedSoundUsesDefaultsUntilTheNextSave() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let preferences = OutputPreferences(defaults: defaults, support: root)
    var data = Data(#"{"muted":true}"#.utf8)
    data.append(Data(repeating: 32, count: (64 << 10) - data.count))
    defaults.set(data, forKey: OutputPreferences.key(id))
    #expect(preferences.load(id).muted)
    data.append(32)
    defaults.set(data, forKey: OutputPreferences.key(id))
    #expect(preferences.load(id) == OutputLevel())
    #expect(defaults.data(forKey: OutputPreferences.key(id)) == data)
    preferences.save(OutputLevel(muted: true), for: id)
    #expect(preferences.load(id).muted)
    let folder = PlayerData.Support.recovered.inFolder(root)
    let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    let copy = try #require(copies.first)
    #expect(try Data(contentsOf: copy) == data)
  }

  @Test func choicesFollowTheInstanceUntilRemoval() throws {
    let other = UUID()
    let preferences = OutputPreferences(defaults: defaults)
    let quiet = OutputLevel(gain: 0.2, muted: true)
    let loud = OutputLevel(gain: 0.9)
    preferences.save(quiet, for: id)
    preferences.save(loud, for: other)
    let reopened = OutputPreferences(defaults: defaults)
    #expect(reopened.load(id) == quiet)
    try InstancePreferences.forget(id, defaults: defaults, output: preferences)
    #expect(defaults.values[OutputPreferences.key(id)] == nil)
    #expect(preferences.load(id) == OutputLevel())
    #expect(reopened.load(other) == loud)
  }

  @Test func onlyEnginesWithSpeakerControlsGetTheSavedLevel() {
    let preferences = OutputPreferences(defaults: defaults)
    func arguments(_ engine: Set<String>) -> [String] {
      RuntimeGates.bootOptions(for: id, engine: engine, cameraAuthorized: false, output: preferences).arguments
    }
    preferences.save(OutputLevel(gain: 0.5, muted: true), for: id)
    #expect(arguments(["microphone"]).isEmpty)
    #expect(arguments(["output-gain"]) == ["--output-gain", "0.5", "--output-muted"])
    preferences.save(OutputLevel(gain: 0), for: id)
    #expect(arguments(["output-gain"]) == ["--output-gain", "0.0"])
  }

  @Test func stoppedControlsAndBootUseTheLatestWriteWhenDefaultsLag() throws {
    let preferences = OutputPreferences(defaults: defaults)
    preferences.save(OutputLevel(gain: 0.5, muted: true), for: id)
    let previous = try #require(defaults.values[OutputPreferences.key(id)])
    defaults.stale = previous
    preferences.save(OutputLevel(gain: 0), for: id)
    #expect(preferences.load(id) == OutputLevel(gain: 0))
    let options = RuntimeGates.bootOptions(
      for: id, engine: ["output-gain"], cameraAuthorized: false, output: preferences)
    #expect(options.arguments == ["--output-gain", "0.0"])
    defaults.stale = nil
    #expect(OutputPreferences(defaults: defaults).load(id) == OutputLevel(gain: 0))
  }

  @Test(arguments: [#"{"muted":true}"#, #"{"gain":2,"muted":true}"#, #"{"gain":"bad","muted":true}"#])
  func aDamagedGainDoesNotUnmute(_ json: String) {
    defaults.set(Data(json.utf8), forKey: OutputPreferences.key(id))
    #expect(OutputPreferences(defaults: defaults).load(id).arguments.contains("--output-muted"))
  }

  @Test func aDamagedMuteDoesNotDiscardTheGain() {
    defaults.set(Data(#"{"gain":0.25,"muted":4}"#.utf8), forKey: OutputPreferences.key(id))
    #expect(OutputPreferences(defaults: defaults).load(id) == OutputLevel(gain: 0.25))
  }

  @Test func onlyAnExplicitRefusalRollsBackTheSavedChoice() {
    let preferences = OutputPreferences(defaults: defaults)
    var output = AndroidOutput(OutputLevel())
    output.select(.mute(!output.wanted.muted), for: id, preferences: preferences)
    #expect(preferences.load(id).muted)
    output.select(.mute(!output.wanted.muted), for: id, preferences: preferences)
    #expect(!preferences.load(id).muted)
    output.finish(.accepted, for: id, preferences: preferences)
    #expect(!preferences.load(id).muted)
    output.finish(.refused, for: id, preferences: preferences)
    #expect(preferences.load(id).muted)
    output.select(.volume(0.3), for: id, preferences: preferences)
    output.finish(.unknown, for: id, preferences: preferences)
    #expect(preferences.load(id) == OutputLevel(gain: 0.3, muted: true))
    output.refresh(OutputLevel(gain: 0.3, muted: true))
    #expect(output.selected == preferences.load(id))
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

  @Test func unmuteRestoresTheVolumeChosenBeforeIt() {
    var output = AndroidOutput(OutputLevel())
    output.select(.mute(true))
    output.select(.volume(0.2))
    output.select(.mute(false))
    output.select(.volume(0.3))

    var unmuted: [Double] = []
    while output.next != nil {
      output.finish(.accepted)
      if !output.acknowledged.muted { unmuted.append(output.acknowledged.gain) }
    }
    #expect(unmuted == [0.2, 0.3])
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
