import Foundation
import Testing
import TestSupport

@testable import PlayerCore

@Suite("A copied, moved or restored instance", .offSwiftThreads)
struct InstanceOriginTests {
  private static let words = "instance-state verified-boot updates-in-place min-rollback instance-adopt"
  private static let refusedState = "state=damaged reason=replaced-disks current=2"

  /// A script stands in for the engine. It never checks anything itself.
  @discardableResult
  private func withTools<Value>(
    words: String = Self.words + " instance-identity", state: String = Self.refusedState,
    onState: String = ":", adopt: String = "exit 0", boot: BootMode = .release(Data([1]), minimumRollback: 1002),
    _ body: (InstanceTools, UUID, URL, UserDefaults) throws -> Value
  ) throws -> Value {
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "origin-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let binary = try InstanceEngineTests.binary(
      in: folder,
      script: """
        case "$1" in
          --features) echo '\(words)' ;;
          state) \(onState); cat "$folder/state" ;;
          adopt) \(adopt) ;;
        esac
        """)
    try Data(state.utf8).write(to: folder.appending(path: "state"))
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let id = try store.create(release: nil).id
    let instance = store.directory(id)
    try Data("manifest".utf8).write(to: instance.appending(path: "instance.manifest"))
    for name in ["disks-1", "disks-2"] {
      try FileManager.default.createDirectory(at: instance.appending(path: name), withIntermediateDirectories: false)
    }
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    return try body(try InstanceTools(binary: binary, boot: boot, store: store), id, folder, defaults)
  }

  private func adoptions(_ folder: URL) throws -> [String] {
    try String(contentsOf: folder.appending(path: "calls"), encoding: .utf8)
      .split(separator: "\n").map(String.init).filter { $0.hasPrefix("adopt") }
  }

  private func refusal(_ tools: InstanceTools, _ id: UUID) throws -> InstanceOrigin.Refused {
    try #require(throws: InstanceOrigin.Refused.self) {
      try tools.checkOrigin(of: id, try tools.engine.state(of: tools.store.directory(id)))
    }
  }

  private func example(state: String = Self.refusedState, renews: Bool = true) throws -> InstanceOrigin.Refused {
    try withTools(words: Self.words + (renews ? " instance-identity" : ""), state: state) { tools, id, _, _ in
      try refusal(tools, id)
    }
  }

  // MARK: - What asks

  @Test func choosingItIsRefusedForThisReasonAlone() throws {
    func choose(_ tools: InstanceTools, _ id: UUID) throws {
      let entry = try #require(tools.store.entries().first { $0.instance == id })
      _ = try tools.validateSelection(
        entry, boot: .green(key: TestRelease.key), canChooseKey: true, downloaded: nil)
    }
    try withTools { tools, id, _, _ in
      #expect(throws: InstanceOrigin.Refused.self) { try choose(tools, id) }
    }
    for reason in ["disks", "manifest", "no-manifest", "unknown-disks", "leftover-disks"] {
      try withTools(state: "state=damaged reason=\(reason)") { tools, id, _, _ in
        #expect(throws: PlayerError.self) { try choose(tools, id) }
      }
    }
    // A record that belongs to another instance keeps its own error.
    try withTools { tools, id, _, _ in
      let file = tools.store.directory(id).appending(path: InstanceRecord.fileName)
      try Data(#"{"format":1}"#.utf8).write(to: file)
      #expect(throws: PlayerError.self) { try choose(tools, id) }
    }
    try withTools(words: "instance-state verified-boot updates-in-place min-rollback") { tools, id, _, _ in
      #expect(throws: PlayerError.self) { try choose(tools, id) }
    }
  }

  @Test func anIncompleteRestoreOrALinkCannotAskForAdoption() throws {
    try withTools { tools, id, folder, _ in
      func check(_ state: String) {
        #expect(throws: PlayerError.self) { try tools.checkOrigin(of: id, InstanceState(line: state)) }
      }
      check("state=damaged reason=replaced-disks")
      let pending = Self.refusedState + " previous=1"
      for name in ["disks-1", "disks-2", "instance.manifest"] {
        let original = tools.store.directory(id).appending(path: name)
        let saved = folder.appending(path: name)
        try FileManager.default.moveItem(at: original, to: saved)
        check(pending)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: saved)
        check(pending)
        try FileManager.default.removeItem(at: original)
        try FileManager.default.moveItem(at: saved, to: original)
      }
    }
  }

  private struct Other: Error {}

  @MainActor @Test func asksOnceAndGoesOnWithTheAnswer() async throws {
    let refused = try example()
    var asked = 0
    var attempts: [InstanceOrigin.Answer?] = []
    /// `settled` says whether the answer satisfies the engine.
    func settle(_ answer: InstanceOrigin.Answer?, settled: Bool = true) async throws -> String? {
      (asked, attempts) = (0, [])
      return try await InstanceOrigin.settle { answered in
        attempts.append(answered?.answer)
        if answered == nil || !settled { throw refused }
        return "started"
      } ask: { _ in
        asked += 1
        return answer
      }
    }
    for answer in [InstanceOrigin.Answer.original, .copy] {
      #expect(try await settle(answer) == "started")
      #expect(asked == 1 && attempts == [nil, answer])
    }
    #expect(try await settle(nil) == nil)
    #expect(asked == 1 && attempts == [nil])
    await #expect(throws: InstanceOrigin.Refused.self) { _ = try await settle(.copy, settled: false) }
    #expect(asked == 1 && attempts.count == 2)
  }

  @MainActor @Test func nobodyIsAskedForAnAutomaticStartOrAnotherError() async throws {
    let refused = try example()
    await #expect(throws: InstanceOrigin.Refused.self) {
      _ = try await InstanceOrigin.settle({ _ -> Int in throw refused }, ask: nil)
    }
    await #expect(throws: Other.self) {
      _ = try await InstanceOrigin.settle { _ -> Int in throw Other() } ask: { _ in
        Issue.record("Asked about another error")
        return .copy
      }
    }
  }

  // MARK: - What the engine hears

  @Test(arguments: [InstanceOrigin.Answer.original, .copy], [true, false])
  func onlyACopyWithTheFeatureSaysCopy(answer: InstanceOrigin.Answer, renews: Bool) throws {
    try withTools(words: Self.words + (renews ? " instance-identity" : "")) { tools, id, folder, defaults in
      try tools.adopt(.init(refused: try refusal(tools, id), answer: answer), defaults: defaults)
      let call = try #require(try adoptions(folder).first)
      #expect(try adoptions(folder).count == 1)
      let copy = answer == .copy && renews ? " --copy" : ""
      #expect(call.hasPrefix("adopt --instance \(tools.store.directory(id).path)\(copy) --avb-key "))
      #expect(call.hasSuffix(" --avb-min-rollback 1002"))
    }
  }

  @Test func theDeveloperEngineGetsNoKey() throws {
    try withTools(words: "instance-state instance-adopt", boot: .developer) { tools, id, folder, defaults in
      try tools.adopt(.init(refused: try refusal(tools, id), answer: .original), defaults: defaults)
      #expect(try adoptions(folder) == ["adopt --instance \(tools.store.directory(id).path)"])
    }
  }

  @Test func anAnswerAboutAnotherStateChangesNothing() throws {
    try withTools { tools, id, folder, defaults in
      let refused = try refusal(tools, id)
      try Data("state=damaged reason=replaced-disks current=3".utf8)
        .write(to: folder.appending(path: "state"))
      #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .original), defaults: defaults)
      }
      #expect(try adoptions(folder).isEmpty)
    }
  }

  @Test func aHeldInstanceCannotAskOrUseAnEarlierAnswer() throws {
    try withTools { tools, id, folder, defaults in
      let refused = try refusal(tools, id)
      let answered = InstanceOrigin.Answered(refused: refused, answer: .original)
      let permission = "accessibilitySharing.\(id).\(UUID())"
      let revision = UUID().uuidString
      defaults.set(revision, forKey: permission)
      let lock = try InstanceLock(folder: tools.store.directory(id))
      #expect(throws: PlayerError.self) { try tools.adopt(answered, defaults: defaults) }
      lock.unlock()

      let held = Self.refusedState + " held=yes"
      try Data(held.utf8).write(to: folder.appending(path: "state"))
      let first = #expect(throws: PlayerError.self) {
        try tools.checkOrigin(of: id, InstanceState(line: held))
      }
      #expect(first?.message == InstanceStore.engineBusy.message)
      let retry = #expect(throws: PlayerError.self) { try tools.adopt(answered, defaults: defaults) }
      #expect(retry?.message == InstanceStore.engineBusy.message)
      #expect(defaults.string(forKey: permission) == revision)
      #expect(try adoptions(folder).isEmpty)
    }
  }

  @Test(arguments: ["instance.manifest", "disks-1", "disks-2"])
  func replacingTheManifestOrEitherDiskInvalidatesTheAnswer(name: String) throws {
    try withTools(state: Self.refusedState + " previous=1") { tools, id, folder, defaults in
      let refused = try refusal(tools, id)
      let permission = "accessibilitySharing.\(id).\(UUID())"
      let revision = UUID().uuidString
      defaults.set(revision, forKey: permission)
      let original = tools.store.directory(id).appending(path: name)
      let saved = folder.appending(path: "saved")
      try FileManager.default.moveItem(at: original, to: saved)
      try FileManager.default.copyItem(at: saved, to: original)
      let error = #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .copy), defaults: defaults)
      }
      #expect(error?.message.contains(id.uuidString) == false)
      #expect(defaults.string(forKey: permission) == revision)
      #expect(try adoptions(folder).isEmpty)
    }
  }

  @Test func aReplacementInstanceGetsNoLockFileOrAdoption() throws {
    try withTools { tools, id, folder, defaults in
      let refused = try refusal(tools, id)
      let instance = tools.store.directory(id)
      let saved = folder.appending(path: "saved")
      try FileManager.default.moveItem(at: instance, to: saved)
      try FileManager.default.copyItem(at: saved, to: instance)
      #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .original), defaults: defaults)
      }
      #expect(!FileManager.default.fileExists(atPath: instance.appending(path: InstanceLock.fileName).path))
      #expect(try adoptions(folder).isEmpty)
    }
  }

  @Test(arguments: [#"echo changed >> "$3/instance.manifest""#, #"mkdir "$3/.disks-3.new""#])
  func theDisksAreCheckedAfterTheEngineReplies(change: String) throws {
    let onState = #"if [ -f "$3/Instance.lock" ]; then \#(change); fi"#
    try withTools(onState: onState) { tools, id, folder, defaults in
      let refused = try refusal(tools, id)
      #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .original), defaults: defaults)
      }
      #expect(try adoptions(folder).isEmpty)
    }
  }

  @Test(arguments: [InstanceOrigin.Answer.original, .copy], [true, false])
  func adoptionWithdrawsSharingEvenIfTheEngineRefuses(answer: InstanceOrigin.Answer, succeeds: Bool) throws {
    try withTools(adopt: succeeds ? "exit 0" : "exit 79") { tools, id, folder, defaults in
      let guest = UUID()
      let managed = "accessibilitySharing.\(id).\(guest)"
      let attached = "accessibilitySharing.attached.\(guest)"
      let other = "accessibilitySharing.\(UUID()).\(guest)"
      let revision = UUID().uuidString
      for key in [managed, attached, other] { defaults.set(revision, forKey: key) }

      let refused = try refusal(tools, id)
      #expect(defaults.string(forKey: managed) == revision)
      let answered = InstanceOrigin.Answered(refused: refused, answer: answer)
      if succeeds {
        try tools.adopt(answered, defaults: defaults)
      } else {
        #expect(throws: PlayerError.self) { try tools.adopt(answered, defaults: defaults) }
      }
      #expect(try adoptions(folder).count == 1)
      #expect(defaults.string(forKey: managed) == "denied")
      #expect(defaults.string(forKey: attached) == "denied")
      #expect(defaults.string(forKey: other) == revision)
    }
  }

  @Test func theLogHasTheAnswerAndNeitherPathsNorIdentifiers() throws {
    let output =
      #"echo "state=confirmed vbmeta=5ec4e7"; echo "error: instance: busy: $3 is in use" >&2; exit 81"#
    try withTools(adopt: output) { tools, id, _, defaults in
      let refused = try refusal(tools, id)
      let error = #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .copy), defaults: defaults)
      }
      #expect(error?.message.contains("still using this Android instance") == true)
      let instance = tools.store.directory(id)
      let log = try String(contentsOf: instance.appending(path: "engine.log"), encoding: .utf8)
      #expect(log.contains("Emulatte ran avo-vmm adopt --copy, exit 81 busy"))
      #expect(!log.contains("/") && !log.contains(id.uuidString) && !log.contains("5ec4e7"))
    }
  }

  @Test func aRefusedInstanceCanStillGoToTheTrash() throws {
    // Also after `adopt` failed, which leaves the state as it was.
    try withTools(adopt: "echo 'error: instance: damaged: disks' >&2; exit 81") { tools, id, folder, defaults in
      let refused = try refusal(tools, id)
      #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .copy), defaults: defaults)
      }
      let entry = try #require(tools.store.entries().first { $0.instance == id })
      #expect(try tools.checkRemoval(entry).kind == .damaged(reason: "replaced-disks"))
      // Not while an engine holds it.
      try Data((Self.refusedState + " held=yes").utf8).write(to: folder.appending(path: "state"))
      #expect(throws: PlayerError.self) { try tools.checkRemoval(entry) }
    }
  }

  // MARK: - What the person reads

  @Test func theQuestionSaysWhatEachAnswerDoes() throws {
    func text(_ state: String, renews: Bool) throws -> String {
      InstanceOrigin.explanation(try example(state: state, renews: renews))
    }
    let usual = try text(Self.refusedState, renews: true)
    #expect(usual.contains("Choose Open as Original if you moved or restored it"))
    #expect(usual.contains("Choose Open as Copy if you still use the original."))
    #expect(usual.contains("new device identifiers, and apps may ask you to sign in again"))
    #expect(usual.contains("Either choice turns off accessibility sharing"))
    #expect(!usual.contains("only updated Emulatte"))
    // An engine that can't renew them must not promise it.
    #expect(try !text(Self.refusedState, renews: false).contains("new device identifiers"))
    #expect(try text(Self.refusedState + " previous=1", renews: true).contains("only updated Emulatte"))
  }
}
