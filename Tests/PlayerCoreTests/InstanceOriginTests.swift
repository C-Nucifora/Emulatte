import Foundation
import Testing

@testable import PlayerCore

@Suite("A copied, moved or restored instance", .offSwiftThreads)
struct InstanceOriginTests {
  private static let words = "instance-state verified-boot updates-in-place min-rollback instance-adopt"
  private static let refusedState = "state=damaged reason=replaced-disks current=2"

  /// A script stands in for the engine. It never checks anything itself.
  private func withTools(
    words: String = Self.words + " instance-identity", state: String = Self.refusedState,
    adopt: String = "exit 0", boot: BootMode = .release(Data([1]), minimumRollback: 1002),
    _ body: (InstanceTools, UUID, URL) throws -> Void
  ) throws {
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "origin-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let binary = try InstanceEngineTests.binary(
      in: folder,
      script: """
        case "$1" in
          --features) echo '\(words)' ;;
          state) cat "$folder/state" ;;
          adopt) \(adopt) ;;
        esac
        """)
    try Data(state.utf8).write(to: folder.appending(path: "state"))
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let id = try store.create(release: nil).id
    try body(try InstanceTools(binary: binary, boot: boot, store: store), id, folder)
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

  // MARK: - What asks

  @Test func choosingItIsRefusedForThisReasonAlone() throws {
    func choose(_ tools: InstanceTools, _ id: UUID) throws {
      let entry = try #require(tools.store.entries().first { $0.instance == id })
      _ = try tools.validateSelection(
        entry, boot: .green(key: TestRelease.key), canChooseKey: true, downloaded: nil)
    }
    try withTools { tools, id, _ in
      #expect(throws: InstanceOrigin.Refused.self) { try choose(tools, id) }
    }
    for reason in ["disks", "manifest", "no-manifest", "unknown-disks", "leftover-disks"] {
      try withTools(state: "state=damaged reason=\(reason)") { tools, id, _ in
        #expect(throws: PlayerError.self) { try choose(tools, id) }
      }
    }
    // A record that belongs to another instance keeps its own error.
    try withTools { tools, id, _ in
      let file = tools.store.directory(id).appending(path: InstanceRecord.fileName)
      try Data(#"{"format":1}"#.utf8).write(to: file)
      #expect(throws: PlayerError.self) { try choose(tools, id) }
    }
    try withTools(words: "instance-state verified-boot updates-in-place min-rollback") { tools, id, _ in
      #expect(throws: PlayerError.self) { try choose(tools, id) }
    }
  }

  private struct Other: Error {}

  @MainActor @Test func asksOnceAndGoesOnWithTheAnswer() async throws {
    let refused = InstanceOrigin.Refused(
      id: UUID(), state: InstanceState(kind: .damaged(reason: "replaced-disks")), renewsIdentifiers: true)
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

  @MainActor @Test func nobodyIsAskedForAnAutomaticStartOrAnotherError() async {
    let refused = InstanceOrigin.Refused(
      id: UUID(), state: InstanceState(kind: .damaged(reason: "replaced-disks")), renewsIdentifiers: true)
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
    try withTools(words: Self.words + (renews ? " instance-identity" : "")) { tools, id, folder in
      try tools.adopt(.init(refused: try refusal(tools, id), answer: answer))
      let call = try #require(try adoptions(folder).first)
      #expect(try adoptions(folder).count == 1)
      let copy = answer == .copy && renews ? " --copy" : ""
      #expect(call.hasPrefix("adopt --instance \(tools.store.directory(id).path)\(copy) --avb-key "))
      #expect(call.hasSuffix(" --avb-min-rollback 1002"))
    }
  }

  @Test func theDeveloperEngineGetsNoKey() throws {
    try withTools(words: "instance-state instance-adopt", boot: .developer) { tools, id, folder in
      try tools.adopt(.init(refused: try refusal(tools, id), answer: .original))
      #expect(try adoptions(folder) == ["adopt --instance \(tools.store.directory(id).path)"])
    }
  }

  @Test func anAnswerAboutAnotherStateChangesNothing() throws {
    try withTools { tools, id, folder in
      let refused = try refusal(tools, id)
      try Data("state=damaged reason=replaced-disks current=3".utf8)
        .write(to: folder.appending(path: "state"))
      #expect(throws: PlayerError.self) { try tools.adopt(.init(refused: refused, answer: .original)) }
      #expect(try adoptions(folder).isEmpty)
    }
  }

  @Test func theLogHasTheAnswerAndNeitherPathsNorIdentifiers() throws {
    let output =
      #"echo "state=confirmed vbmeta=5ec4e7"; echo "error: instance: busy: $3 is in use" >&2; exit 81"#
    try withTools(adopt: output) { tools, id, _ in
      let refused = try refusal(tools, id)
      let error = #expect(throws: PlayerError.self) {
        try tools.adopt(.init(refused: refused, answer: .copy))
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
    try withTools(adopt: "echo 'error: instance: damaged: disks' >&2; exit 81") { tools, id, folder in
      let refused = try refusal(tools, id)
      #expect(throws: PlayerError.self) { try tools.adopt(.init(refused: refused, answer: .copy)) }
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
      InstanceOrigin.explanation(
        .init(id: UUID(), state: try InstanceState(line: state), renewsIdentifiers: renews))
    }
    let usual = try text(Self.refusedState, renews: true)
    #expect(usual.contains("Choose Open as Original if you moved or restored it"))
    #expect(usual.contains("Choose Open as Copy if you still use the original."))
    #expect(usual.contains("new device identifiers, and apps may ask you to sign in again"))
    #expect(!usual.contains("only updated Emulatte"))
    // An engine that can't renew them must not promise it.
    #expect(try !text(Self.refusedState, renews: false).contains("new device identifiers"))
    #expect(try text(Self.refusedState + " previous=1", renews: true).contains("only updated Emulatte"))
  }
}
