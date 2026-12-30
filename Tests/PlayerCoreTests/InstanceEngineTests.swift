#if os(macOS)
  import Darwin
#endif
import Foundation
import ImageStore
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

@Suite("Engine commands that don't start Android", .offSwiftThreads)
struct InstanceEngineTests {
  /// A shell script that stands in for the engine and records its arguments.
  private func engine(_ script: String) throws -> (engine: InstanceEngine, folder: URL) {
    let folder = FileManager.default.temporaryDirectory
      .appending(path: "engine-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let binary = try Self.binary(in: folder, script: script)
    return (InstanceEngine(binary: binary), folder)
  }

  static func binary(in folder: URL, script: String) throws -> URL {
    // A parallel child can inherit the writer on Linux. Execute a fixed script
    // so an open response file cannot make exec fail with ETXTBSY.
    let binary = folder.appending(path: "avo-vmm")
    let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    try Data(script.utf8).write(to: folder.appending(path: "response"))
    try FileManager.default.createSymbolicLink(
      at: binary, withDestinationURL: tests.appending(path: "Fixtures/instance-engine.sh"))
    return binary
  }

  private func calls(_ folder: URL) throws -> [String] {
    try String(contentsOf: folder.appending(path: "calls"), encoding: .utf8)
      .split(separator: "\n").map(String.init)
  }

  @Test func runtimeMustBeOutsideTheInstanceEvenThroughALink() throws {
    let (_, folder) = try engine("exit 0")
    defer { try? FileManager.default.removeItem(at: folder) }
    let instance = folder.appending(path: "instance")
    let runtime = instance.appending(path: "runtime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    let link = folder.appending(path: "temporary")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: runtime)
    for path in [instance, runtime, link] {
      let failure = #expect(throws: PlayerError.self) {
        try InstanceEngine.checkRuntime(path, outside: instance)
      }
      #expect(failure?.message.contains(RuntimeLabels.restartMac) == true)
    }
    let sibling = folder.appending(path: "instance-2")
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)
    try InstanceEngine.checkRuntime(sibling, outside: instance)
    let alias = folder.appending(path: "outside")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sibling)
    try InstanceEngine.checkRuntime(alias, outside: instance)
    #expect(throws: PlayerError.self) {
      try InstanceEngine.checkRuntime(folder.appending(path: "missing"), outside: instance)
    }
    #if os(macOS)
      let alternate = folder.appending(path: "INSTANCE/runtime")
      if FileManager.default.fileExists(atPath: alternate.path) {
        #expect(throws: PlayerError.self) { try InstanceEngine.checkRuntime(alternate, outside: instance) }
      }
      for path in ["/var/tmp", "/private/var/tmp"] {
        try InstanceEngine.checkRuntime(URL(filePath: path), outside: instance)
      }
      let path = try #require(realpath(runtime.path, nil))
      defer { free(path) }
      let data = URL(filePath: "/System/Volumes/Data" + String(cString: path))
      if FileManager.default.fileExists(atPath: data.path) {
        #expect(throws: PlayerError.self) { try InstanceEngine.checkRuntime(data, outside: instance) }
      }
    #endif
  }

  @Test func removalRequiresARecognisedEngineReply() throws {
    let features: Set<String> = [EngineWord.instanceState]
    let damage = InstanceEngine.Output(status: 0, output: "state=damaged reason=disks", errors: "")
    #expect(throws: PlayerError.self) { try InstanceState.forRemoval(damage, features: []) }
    #expect(try InstanceState.forRemoval(damage, features: features).kind == .damaged(reason: "disks"))
    for (word, kind) in [("old-layout", InstanceState.Kind.oldLayout),
                         ("new-layout", .newLayout), ("damaged", .damaged(reason: nil))] {
      let (engine, folder) = try engine("echo 'error: instance: \(word): cannot open' >&2; exit 81")
      defer { try? FileManager.default.removeItem(at: folder) }
      #expect(throws: PlayerError.self) { try engine.state(of: folder) }
      #expect(try engine.removalState(of: folder, features: features).kind == kind)
      let line = InstanceEngine.Output(status: 0, output: "state=\(word)", errors: "")
      #expect(try InstanceState.forRemoval(line, features: features).kind == kind)
    }
    let busy = #expect(throws: PlayerError.self) {
      try InstanceState.forRemoval(
        .init(status: 81, output: "", errors: "error: instance: busy: locked"), features: features)
    }
    #expect(busy?.message == InstanceStore.engineBusy.message)
    let bad: [InstanceEngine.Output] = [
      .init(status: 1, output: "", errors: "error: instance: old-layout: failed"),
      .init(status: 81, output: "", errors: "error: instance: unknown: failed"),
      .init(status: 81, output: "", errors: "error: update: damaged: failed"),
      .init(status: 81, output: "state=none held=yes", errors: "error: instance: old-layout"),
      .init(status: 81, output: "", errors: "error: instance: busy\nerror: instance: damaged"),
      .init(status: 0, output: "state=confirmed", errors: "error: unrelated"),
      .init(status: 0, output: "state=unknown", errors: ""),
      .init(status: 0, output: "state=damaged reason=future", errors: ""),
      .init(status: 0, output: "state=none held=maybe", errors: ""),
      .init(status: 0, output: "state=none held=yes\nstate=none", errors: ""),
    ]
    for reply in bad {
      let error = #expect(throws: PlayerError.self) { try InstanceState.forRemoval(reply, features: features) }
      #expect(error?.message == InstanceText.cannotCheckRemoval)
    }
    let missing = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let failure = #expect(throws: PlayerError.self) {
      try InstanceEngine(binary: missing).removalState(of: missing, features: features)
    }
    #expect(failure?.message == InstanceText.cannotCheckRemoval)
  }

  @Test func asksForTheStateAndReadsTheLastLine() throws {
    let (engine, folder) = try engine("echo 'state=none clone=yes'")
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(try engine.state(of: folder) == InstanceState(kind: .none))
    #expect(try calls(folder) == ["state --instance \(folder.path)"])
  }

  @Test func aFolderThatIsNotPrivateOrALineFromTheFutureIsAnError() throws {
    let (refusing, first) = try engine("exit 1")
    defer { try? FileManager.default.removeItem(at: first) }
    let refused = #expect(throws: PlayerError.self) { try refusing.state(of: first) }
    #expect(refused?.message ==
      "Emulatte couldn’t check this Android instance. Its folder must belong to this Mac account. Click Show in Finder and check that only this account can open the folder.")
    let (strange, second) = try engine("echo 'state=confirmed'")
    defer { try? FileManager.default.removeItem(at: second) }
    let unread = #expect(throws: PlayerError.self) { try strange.state(of: second) }
    #expect(unread?.message.contains("Update Emulatte") == true)
  }

  @Test func passesTheUpdateArgumentsAndReadsTheRefusal() throws {
    let (engine, folder) = try engine(
      """
      echo 'cloning userdata.img'
      echo 'warning: slow volume' >&2
      echo 'error: update: no-space: needs 5 bytes and 1 is free' >&2
      exit 80
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let images = folder.appending(path: "Images")
    let key = folder.appending(path: "key")
    let refusal = try engine.update(images: images, instance: folder, key: key, label: "a91b")
    #expect(refusal == EngineRefusal(
      status: 80, subject: "update", word: "no-space", reason: "needs 5 bytes and 1 is free"))
    _ = try engine.revert(instance: folder, key: key)
    #expect(try calls(folder) == [
      "update \(images.path) --instance \(folder.path) --avb-key \(key.path) --label a91b",
      "update --revert --instance \(folder.path) --avb-key \(key.path)",
    ])
    // What the command printed is kept for diagnostics.
    let log = try String(contentsOf: folder.appending(path: "engine.log"), encoding: .utf8)
    #expect(log.contains("Emulatte ran avo-vmm update, exit 80"))
    #expect(log.contains("cloning userdata.img") && log.contains("no-space"))
  }

  @Test func bothUpdateCommandsPassTheRollbackMinimum() throws {
    let (engine, folder) = try engine("exit 0")
    defer { try? FileManager.default.removeItem(at: folder) }
    let key = folder.appending(path: "key")
    _ = try engine.update(
      images: folder, instance: folder, key: key, label: "a91b", minimumRollback: 1002)
    _ = try engine.revert(instance: folder, key: key, minimumRollback: 1002)
    _ = try engine.revert(instance: folder, key: key, minimumRollback: 1002, ifUnstarted: 7)
    let checks = "--instance \(folder.path) --avb-key \(key.path) --avb-min-rollback 1002"
    #expect(try calls(folder) == [
      "update \(folder.path) \(checks) --label a91b", "update --revert \(checks)",
      "update --revert \(checks) --if-unstarted 7",
    ])
    let limited = BootMode.release(Data([1]), minimumRollback: 1002)
    #expect(throws: PlayerError.self) {
      try limited.checkEngine(identity: nil, features: ["verified-boot", "updates-in-place"])
    }
    #expect(try BootMode.developer.arguments(in: folder).isEmpty)
  }

  @Test func successIsNoRefusal() throws {
    let (engine, folder) = try engine("echo 'state=pending'")
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(try engine.update(images: folder, instance: folder, key: folder, label: nil) == nil)
    #expect(try calls(folder) == ["update \(folder.path) --instance \(folder.path) --avb-key \(folder.path)"])
  }

  @Test func renameDoesNotNeedAWorkingEngine() throws {
    let (engine, folder) = try engine("""
      case "$1" in
        --features) echo 'instance-state instance-held' ;;
        state) exit 1 ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    _ = try store.create(release: nil)
    let entry = try #require(store.entries().first)
    let tools = try InstanceTools(binary: engine.binary, boot: .developer, store: store)
    try store.rename(entry, to: "Work", tools: tools)
    #expect(try calls(folder).contains("state --instance \(entry.folder.path)"))
    #expect(try InstanceRecord.read(in: entry.folder)?.name == "Work")
  }

  @Test(arguments: ["replaced-disks", "leftover-disks"])
  func removalRecognisesDamageOnlyWithTheMatchingEngine(reason: String) throws {
    let (engine, folder) = try engine(
      """
      case "$1" in
        --features) echo "instance-state $(cat "$folder/words")" ;;
        state) cat "$folder/state" ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    _ = try store.create(release: nil)
    let entry = try #require(store.entries().first)
    let state = folder.appending(path: "state")
    let line = "state=damaged reason=\(reason)"
    try Data(line.utf8).write(to: state)
    func tools(_ words: String) throws -> InstanceTools {
      try Data(words.utf8).write(to: folder.appending(path: "words"))
      return try InstanceTools(binary: engine.binary, boot: .developer, store: store)
    }
    for words in ["", "instance-held", "instance-adopt"] {
      // Engines that predate instance-held can already identify a restored copy.
      if reason == "replaced-disks", words == "instance-adopt" {
        #expect(try tools(words).checkRemoval(entry).kind == .damaged(reason: reason))
      } else {
        let failure = #expect(throws: PlayerError.self) { try tools(words).checkRemoval(entry) }
        #expect(failure?.message == InstanceText.cannotCheckRemoval)
      }
    }
    let current = try tools("instance-held instance-adopt")
    #expect(try current.checkRemoval(entry).kind == .damaged(reason: reason))
    if reason == "replaced-disks" {
      try Data((line + " current=3").utf8).write(to: state)
      let single = try current.checkRemoval(entry)
      #expect(single.current?.number == 3)
      try Data((line + " current=3 previous=1").utf8).write(to: state)
      #expect(throws: PlayerError.self) { try current.checkRemoval(entry) }
      #expect(throws: PlayerError.self) {
        try store.remove(entry, state: { try engine.state(of: entry.folder) }) { _ in
          Issue.record("Moved both versions of a replaced instance")
          return nil
        }
      }
    }
    try Data((line + " held=yes").utf8).write(to: state)
    let busy = #expect(throws: PlayerError.self) { try current.remove(entry) }
    #expect(busy?.message == InstanceStore.engineBusy.message)
    try Data("state=damaged reason=future".utf8).write(to: state)
    #expect(throws: PlayerError.self) { try current.checkRemoval(entry) }
    #expect(entry.stillPresent())
  }

  @Test func aHeldFolderCannotBeChangedEvenAfterTheDialogOpens() throws {
    let (engine, folder) = try engine(
      """
      case "$1" in
        --features) echo 'instance-state verified-boot updates-in-place instance-held' ;;
        state) echo '\(InstanceStateTests.pending(attempts: 1)) held=yes' ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let record = try store.create(release: nil)
    let entry = try #require(store.entries().first)
    let tools = try InstanceTools(binary: engine.binary, boot: .release(Data([1])), store: store)
    #expect(try tools.snapshot(of: record.id).inUse)
    let selected = try tools.validateSelection(
      entry, boot: .green(key: InstanceStateTests.key), canChooseKey: true, downloaded: nil)
    #expect(selected.isHeld(by: tools.features))
    let lock = try InstanceLock(folder: entry.folder)
    let running = try tools.snapshot(of: record.id, holding: lock, runningHere: true)
    lock.unlock()
    #expect(!running.inUse)
    #expect(try tools.snapshot(of: record.id, holding: lock, runningHere: true).inUse)
    let rename = #expect(throws: PlayerError.self) { try store.rename(entry, to: "Work", tools: tools) }
    #expect(rename?.message == InstanceText.inUse)
    let original = try InstanceFolder(entry.folder)
    let aside = #expect(throws: PlayerError.self) { try tools.setAside(entry.folder, checking: original) }
    #expect(aside?.message == InstanceText.inUse)
    #expect(throws: PlayerError.self) { try tools.checkRemoval(entry) }
    let next = TestRelease.make(2)
    let release = ImageRelease(
      version: "2", sequence: 2, identity: next.identity, hashes: [:], android: next.android,
      minimumReplaceableSequence: 1)
    #expect(throws: PlayerError.self) { try tools.selectForFirstStart(release, of: record.id) }
    for name in InstanceEngine.systemImages {
      try Data([1]).write(to: folder.appending(path: name))
    }
    let update = #expect(throws: PlayerError.self) {
      try tools.update(record.id, images: folder, release: release)
    }
    #expect(update?.message == UpdateDecision.Refusal.inUse.explanation)
    let failure = #expect(throws: PlayerError.self) {
      try tools.revert(record.id, automatic: false, current: 2)
    }
    #expect(failure?.message == UpdateDecision.Refusal.inUse.explanation)
    #expect(try calls(folder).allSatisfy { !$0.hasPrefix("update ") })
    #expect(try InstanceRecord.read(in: entry.folder) == record)
  }

  @Test func aRecordRestoredWhileReadingTheDisksKeepsItsSettings() throws {
    let (engine, folder) = try engine("""
      case "$1" in
        --features) echo 'instance-state instance-held' ;;
        state) echo 'state=confirmed current=1 boot=orange' ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let tools = try InstanceTools(binary: engine.binary, boot: .developer, store: store)
    var restored = InstanceRecord(name: "Games")
    try restored.set(true, for: "camera")
    let instance = store.directory(restored.id)
    try PlayerPaths.privateDirectory(instance)
    let lock = try InstanceLock(folder: instance)
    defer { lock.unlock() }
    #expect(throws: PlayerError.self) {
      try restored.write(in: instance) { _, _ in throw POSIXError(.ENOSPC) }
    }
    let read = try tools.snapshot(of: restored.id, holding: lock, missingDisks: .refuse) { engine, path in
      // The record was missing at startup. It comes back before the state reply.
      try restored.write(in: path)
      return try engine.state(of: path)
    }
    #expect(read.record == restored)
    #expect(try InstanceRecord.read(in: instance) == restored)
  }

  @Test(arguments: [true, false])
  func firstSetupStopsIfTheDisksReturnWhileCheckingImages(reportsHeld: Bool) throws {
    let (engine, folder) = try engine("""
      case "$1" in
        --features) echo 'instance-state verified-boot\(reportsHeld ? " instance-held" : "")' ;;
        state) cat "$folder/state" ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let tools = try InstanceTools(binary: engine.binary, boot: .release(Data([1])), store: store)
    let made = try store.createForSetup(release: TestRelease.make(1))
    let instance = store.directory(made.record.id)
    let lock = try InstanceLock(folder: instance, checking: made.folder)
    defer { lock.unlock() }
    let state = folder.appending(path: "state")
    try Data("state=none".utf8).write(to: state)
    let empty = try tools.snapshot(of: made.record.id, holding: lock)
    try Data(InstanceStateTests.confirmed(label: "images-1").utf8).write(to: state)
    #expect(throws: PlayerError.self) {
      try tools.willInstall(TestRelease.make(2), in: empty, checking: lock.directory)
    }
    #expect(try InstanceRecord.read(in: instance) == made.record)
  }

  @Test func aHoldDuringSetupNeverReplacesTheFirstReleaseOrPromptsForStorage() throws {
    let (engine, folder) = try engine("""
      case "$1" in
        --features) echo 'instance-state instance-held' ;;
        state) cat "$folder/state" ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let record = try store.create(release: TestRelease.make(1))
    let entry = try #require(store.entries().first)
    let tools = try InstanceTools(binary: engine.binary, boot: .developer, store: store)
    let state = folder.appending(path: "state")
    let lock = try InstanceLock(folder: entry.folder)
    try Data("state=none held=no".utf8).write(to: state)
    let idle = try tools.snapshot(of: record.id, holding: lock)
    try Data("state=none held=yes".utf8).write(to: state)
    for action in [InstanceTools.MissingDisks.ask, .refuse, .inspect] {
      let busy = try tools.snapshot(of: record.id, holding: lock, missingDisks: action)
      #expect(busy.inUse)
      #expect(busy.record == record)
    }
    let failure = #expect(throws: PlayerError.self) {
      try tools.willInstall(TestRelease.make(2), in: idle, checking: lock.directory)
    }
    #expect(failure?.message == InstanceText.inUse)
    lock.unlock()
    #expect(throws: PlayerError.self) {
      try tools.validateSelection(entry, boot: .orange, canChooseKey: true, downloaded: record.release)
    }
    try Data("state=confirmed current=1 boot=orange held=yes".utf8).write(to: state)
    #expect(try tools.snapshot(of: record.id).record == record)
    #expect(try InstanceRecord.read(in: entry.folder) == record)
    try Data("state=confirmed current=1 boot=orange held=no".utf8).write(to: state)
    #expect(try tools.snapshot(of: record.id).record.release == nil)
  }

  @Test func automaticRevertsRecheckTheDisksAndNeverFallBack() throws {
    for (features, state, commands) in [
      ("", "started=no", 0), ("guarded-revert", "", 0), ("guarded-revert", "started=yes", 0),
      ("guarded-revert", "started=no", 1),
    ] {
      let (engine, folder) = try engine(
        """
        case "$1" in
          --features) echo 'instance-state verified-boot updates-in-place min-rollback \(features)' ;;
          state) echo '\(InstanceStateTests.pending(attempts: 0)) \(state)' | sed 's/ *$//' ;;
          update) echo 'error: update: not-unused: changed disks' >&2; exit 80 ;;
        esac
        """)
      defer { try? FileManager.default.removeItem(at: folder) }
      let store = InstanceStore(support: folder.appending(path: "Support"))
      let record = try store.create(release: nil)
      let tools = try InstanceTools(
        binary: engine.binary, boot: .release(Data([1]), minimumRollback: 1002), store: store)
      let result = try tools.revert(record.id, automatic: true, current: 2)
      #expect(result.refusal?.word(of: "update") == "not-unused")
      #expect(result.after.state.kind == .pending && result.after.record.wentBack == nil)
      #expect(result.after.record.returning == nil && result.after.record.returnNotice == nil)
      let reverts = try calls(folder).filter { $0.hasPrefix("update ") }
      #expect(reverts.count == commands)
      #expect(reverts.allSatisfy { $0.hasSuffix("--avb-min-rollback 1002 --if-unstarted 2") })
    }
  }

  @Test func aReturnSurvivesLosingTheAppBeforeItReadsTheResult() throws {
    let (engine, folder) = try engine(
      """
      case "$1" in
        --features) echo 'instance-state verified-boot updates-in-place guarded-revert' ;;
        state)
          if [ -f "$folder/done" ]; then
            echo '\(InstanceStateTests.confirmed())'
          elif [ -f "$folder/interrupted" ]; then
            exit 1
          else
            echo '\(InstanceStateTests.pending(attempts: 0)) started=no'
          fi ;;
        update)
          grep -q '"returning"' "$4/Instance.json" || exit 80
          touch "$folder/interrupted"
          kill -9 $$ ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let id = try store.create(release: nil).id
    let tools = try InstanceTools(binary: engine.binary, boot: .release(Data([1])), store: store)
    #expect(throws: PlayerError.self) { try tools.revert(id, automatic: true, current: 2) }
    let instance = store.directory(id)
    let interrupted = try #require(try InstanceRecord.read(in: instance))
    #expect(interrupted.returning != nil && interrupted.wentBack == nil)
    #expect(interrupted.returnNotice == nil)

    var other = interrupted
    other.follow(try InstanceState(line: InstanceStateTests.confirmed(2, label: InstanceStateTests.other)))
    #expect(other.returning == nil && other.wentBack == nil && other.returnNotice == nil)

    // A new app can read the old state before the engine has switched disks.
    try FileManager.default.removeItem(at: folder.appending(path: "interrupted"))
    let pending = try tools.snapshot(of: id)
    #expect(pending.record.returning == interrupted.returning)
    #expect(pending.record.wentBack == nil && pending.record.returnNotice == nil)
    var replaced = interrupted
    replaced.follow(try InstanceState(line: InstanceStateTests.pending(attempts: 0, label: "different")))
    #expect(replaced.returning == nil)

    try Data().write(to: folder.appending(path: "done"))
    let recovered = try tools.snapshot(of: id)
    let notice = try #require(recovered.record.returnNotice)
    #expect(recovered.record.returning == nil)
    #expect(recovered.record.wentBack?.identity == InstanceStateTests.other)
    #expect(recovered.record.wentBack?.automatic == true)
    #expect(try tools.snapshot(of: id).record.returnNotice == notice)
    try InstanceRecord.update(in: instance) { $0.dismissReturnNotice(UUID()) }
    #expect(try tools.snapshot(of: id).record.returnNotice == notice)
    try InstanceRecord.update(in: instance) { $0.dismissReturnNotice(notice) }
    let read = try tools.snapshot(of: id)
    #expect(read.record.returnNotice == nil && read.record.wentBack == recovered.record.wentBack)
  }

  @Test func anEngineThatHangsDoesNotHoldUpTheApp() throws {
    let (engine, folder) = try engine("exec sleep 30")
    defer { try? FileManager.default.removeItem(at: folder) }
    let started = ContinuousClock.now
    let error = #expect(throws: PlayerError.self) {
      try engine.run(["state"], timeout: .milliseconds(300))
    }
    #expect(error?.message.contains("couldn’t check this Android instance") == true)
    #expect(ContinuousClock.now - started < .seconds(10))
  }

  /// The helper answers the request to stop by becoming another program, which on macOS also gives
  /// it another identity. It leaves a file to show that it did. Every Swift thread is held while
  /// the command is cancelled. Nothing here is timed against the load: a helper that the kill
  /// missed writes a file after a minute, and the wait for it to go gives up after half that.
  /// The grace is long enough for the new program to have started before the kill.
  @Test func aCancelledTaskEndsTheCommand() async {
    await #expect(processExitsWith: .success) {
      try await InstanceEngineTests().cancelCommandUnderLoad()
    }
  }

  private func cancelCommandUnderLoad() async throws {
    // In Python, which can unblock the signal. A helper can start with SIGTERM blocked.
    let (engine, folder) = try engine("""
      exec /usr/bin/env python3 -c '
      import os, signal, sys, time
      here = sys.argv[1]
      def become(*_):
          os.execv(sys.executable, [sys.executable, "-c", "import sys, time; "
              "open(sys.argv[1] + \\".became\\", \\"w\\"); time.sleep(60); "
              "open(sys.argv[1] + \\".outlived\\", \\"w\\")", here])
      signal.signal(signal.SIGTERM, become)
      signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGTERM])
      with open(here + ".new", "w") as ready:
          ready.write(str(os.getpid()))
      os.rename(here + ".new", here + ".started")
      while True:
          time.sleep(0.05)
      ' "$0"
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = engine.binary.appendingPathExtension("started")
    let became = engine.binary.appendingPathExtension("became")
    let outlived = engine.binary.appendingPathExtension("outlived")
    let command = Task.detached(executorPreference: OwnThreadExecutor.shared) {
      try engine.run(["update"], timeout: nil, grace: .seconds(3)).status
    }
    // A thread of its own does the rest, so that it needs no Swift thread while they are held.
    let held = try await bounded(.seconds(150)) {
      try await onOwnThread {
        let pid = try waitForProcessID(in: marker)
        return whileSwiftThreadsAreHeld {
          command.cancel()
          let deadline = ContinuousClock.now + .seconds(30)
          while kill(pid, 0) == 0, ContinuousClock.now < deadline {
            usleep(10_000) // test-wait-ok This polls on its own thread.
          }
          return kill(pid, 0) == -1 && errno == ESRCH
        }
      }
    }
    #expect(held.value)
    #expect(held.throughout)
    let result = try await bounded { await command.result }
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(FileManager.default.fileExists(atPath: became.path))
    #expect(!FileManager.default.fileExists(atPath: outlived.path))
  }

  /// The engine that the UI smoke test uses, with the made-up images of the
  /// fixtures. This keeps the app's parser and the simulated engine in step.
  private func prepareEngine(in root: URL, instance: URL) throws -> InstanceEngine {
    let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    // Makes two image sets and does what a first start does before Android runs.
    let prepare = """
      import sys
      from pathlib import Path
      tests, root = Path(sys.argv[1]), Path(sys.argv[2])
      sys.path[:0] = [str(tests / "Fixtures"), str(tests / "UISmoke")]
      import image_fixture, instances
      (root / "key").write_bytes(image_fixture.android_key())
      for index in (1001, 1002):
          folder = root / str(index)
          folder.mkdir()
          for name in ("boot", "init_boot", "vendor_boot", "super", "userdata"):
              (folder / (name + ".img")).write_bytes(name.encode())
          image_fixture.prepare(folder, root / ("%d.json" % index), index)
      instances.start(Path(sys.argv[3]), root / "1001", root / "key", "first", 1)[0].close()
      """
    let python = Process()
    python.executableURL = URL(filePath: "/usr/bin/env")
    python.arguments = ["python3", "-B", "-c", prepare, tests.path, root.path, instance.path]
    try launchProcess(python)
    python.waitUntilExit()
    try #require(python.terminationStatus == 0)

    return InstanceEngine(binary: tests.appending(path: "UISmoke/avo-vmm"))
  }

  @Test func theSimulatedEngineAndTheAppAgreeOnEveryLine() throws {
    let root = FileManager.default.temporaryDirectory
      .appending(path: "simulated-\(UUID().uuidString)", directoryHint: .isDirectory)
    let instance = root.appending(path: "instance", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: instance, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try prepareEngine(in: root, instance: instance)
    let key = root.appending(path: "key")
    let made = try engine.state(of: instance)
    #expect(made.kind == .confirmed && made.current?.label == "first" && made.attempts == 0)
    #expect(made.rollback == 1001 && made.android?.patch.boot == "2026-11-05")
    #expect(made.dataSize == 1 << 30 && made.canClone)
    guard case .green = made.boot else {
      Issue.record("A release instance reports its key")
      return
    }

    let next = root.appending(path: "1002")
    #expect(try engine.update(images: next, instance: instance, key: key, label: "second") == nil)
    let waiting = try engine.state(of: instance)
    #expect(waiting.kind == .pending && waiting.attempts == 0)
    #expect(waiting.current?.label == "second" && waiting.previous?.label == "first")
    let again = try engine.update(images: next, instance: instance, key: key, label: "third")
    #expect(again?.status == 80 && again?.word(of: "update") == "pending")

    #expect(try engine.revert(instance: instance, key: key) == nil)
    #expect(try engine.state(of: instance) == made)
    let nothing = try engine.revert(instance: instance, key: key)
    #expect(nothing?.status == 80 && nothing?.word(of: "update") == "not-pending")
    let log = try String(contentsOf: instance.appending(path: "engine.log"), encoding: .utf8)
    #expect(log.contains("cloning the data disks") && log.contains("update --revert, exit 80"))
  }

  private func withInstance(
    _ test: (InstanceTools, InstanceRecord, URL, ImageRelease) throws -> Void
  ) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "updates-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let (tools, first, images, release) = try prepareInstance(in: root)
    try test(tools, first, images, release)
  }

  private func prepareInstance(in root: URL) throws
    -> (InstanceTools, InstanceRecord, URL, ImageRelease)
  {
    let store = InstanceStore(support: root)
    var record = try store.create(release: nil)
    let folder = store.directory(record.id)
    let engine = try prepareEngine(in: root, instance: folder)
    let key = try Data(contentsOf: root.appending(path: "key"))
    let tools = try InstanceTools(binary: engine.binary, boot: .release(key), store: store)
    struct Facts: Decodable {
      let identity: String
      let android: AndroidFacts
    }
    func facts(_ index: Int) throws -> Facts {
      let data = try Data(contentsOf: root.appending(path: "\(index).json"))
      return try JSONDecoder().decode(Facts.self, from: data)
    }
    record.release = .init(version: "1", sequence: 1, identity: "first", android: try facts(1001).android)
    try record.write(in: folder)
    let next = try facts(1002)
    let release = ImageRelease(
      version: "2", sequence: 2, identity: next.identity, hashes: [:], android: next.android,
      minimumReplaceableSequence: 1)
    return (tools, record, root.appending(path: "1002"), release)
  }

  @Test func storageFollowsTheSimulatedEnginesPendingUpdate() throws {
    try withInstance { tools, first, images, release in
      let entry = try #require(tools.store.entries().first)
      let disk = entry.folder.appending(path: "disks-1/userdata.img")
      let handle = try FileHandle(forWritingTo: disk)
      try handle.write(contentsOf: Data(repeating: 4, count: 1 << 20))
      try handle.close()
      let pending = try tools.update(first.id, images: images, release: release).after
      let usage = try #require(InstanceStorage.measure(entry, state: pending.state))
      #expect(usage.disks.count == 2)
      #expect(usage.data.apparent == pending.state.dataSize)
      #expect(usage.total.allocated < usage.data.apparent)
      #expect(usage.kept.apparent == usage.disks[1]?.total.apparent)
      #expect(usage.kept.allocated > 0)
      print("Simulated update", usage.summary, "· Android data", usage.data.onDisk,
        "· System images", usage.system.onDisk, "· Kept for going back", usage.kept.onDisk,
        "· Other files", usage.other.onDisk)
    }
  }

  @Test(arguments: ["readable", "damaged", "newer", "wrong instance"])
  func movingSetAsideSettingsOutLetsGoodDisksOpenWithDefaults(kind: String) throws {
    try withInstance { tools, first, _, release in
      let store = tools.store
      let folder = store.directory(first.id)
      let active = folder.appending(path: InstanceRecord.fileName)
      let saved = folder.appending(path: InstanceRecord.setAsideName)
      var camera = CameraSettings()
      camera.enabled = true
      try camera.save(first.id, store: store)
      var features = InstanceFeatures()
      features.allowLocalNetwork = true
      try features.save(first.id, store: store)
      #expect(CameraSettings.load(first.id, store: store).enabled)
      #expect(InstanceFeatures.load(first.id, store: store).allowLocalNetwork)
      switch kind {
      case "damaged": try Data("{".utf8).write(to: active)
      case "newer": try InstanceRecord.update(in: folder) { $0.format += 1 }
      case "wrong instance": try InstanceRecord(name: "Another").write(in: folder)
      default: break
      }
      try FileManager.default.moveItem(at: active, to: saved)
      func select() throws -> InstanceState {
        let entry = try #require(store.entries().first)
        return try tools.validateSelection(
          entry, boot: .green(key: release.android.avbKeySha256), canChooseKey: true, downloaded: nil)
      }
      let blocked = #expect(throws: PlayerError.self) { try select() }
      #expect(blocked?.message.contains("move Instance.json.set-aside out of the folder") == true)
      #expect(blocked?.message.contains("Trash") == false)
      try FileManager.default.moveItem(at: saved, to: store.support.appending(path: "saved"))
      #expect(try select().kind == .confirmed)
      let reopened = try tools.snapshot(of: first.id, holding: nil, missingDisks: .refuse)
      #expect(reopened.record.settings.isEmpty)
      #expect(try InstanceRecord.read(in: folder) == reopened.record)
      #expect(!CameraSettings.load(first.id, store: store).enabled)
      #expect(!InstanceFeatures.load(first.id, store: store).allowLocalNetwork)
    }
  }

  @Test func movingSettingsOutDoesNotBypassDiskChecks() throws {
    try withInstance { tools, first, images, release in
      let store = tools.store
      let folder = store.directory(first.id)
      let saved = folder.appending(path: InstanceRecord.setAsideName)
      try FileManager.default.moveItem(at: folder.appending(path: InstanceRecord.fileName), to: saved)
      try FileManager.default.moveItem(at: saved, to: store.support.appending(path: "saved"))
      let entry = try #require(store.entries().first)
      #expect(throws: PlayerError.self) {
        try tools.validateSelection(entry, boot: .orange, canChooseKey: true, downloaded: nil)
      }
      try first.write(in: folder)
      let update = try tools.update(first.id, images: images, release: release)
      #expect(update.after.state.kind == .pending)
      try FileManager.default.moveItem(at: folder.appending(path: InstanceRecord.fileName), to: saved)
      try FileManager.default.moveItem(at: saved, to: store.support.appending(path: "pending"))
      let reopened = try tools.snapshot(of: first.id)
      #expect(reopened.state.kind == .pending && reopened.record.waiting == nil)
    }
  }

  @Test func pickingAnInstanceChecksTheOriginalFolderRecordAndBootKey() throws {
    try withInstance { tools, first, images, release in
      let store = tools.store
      let entry = try #require(store.entries().first)
      let key = InstanceState.Boot.green(key: release.android.avbKeySha256)
      func check(_ entry: InstanceEntry, boot: InstanceState.Boot? = nil) throws -> InstanceState {
        try tools.validateSelection(entry, boot: boot ?? key, canChooseKey: true, downloaded: nil)
      }
      #expect(try check(entry).kind == .confirmed)
      #expect(throws: PlayerError.self) { try check(entry, boot: .orange) }
      let wrongKey = try #require(#expect(throws: PlayerError.self) { try check(entry, boot: .green(key: "another")) })
      let advice = InstanceText.selectionFailure(wrongKey, usage: nil)
      #expect(advice.contains("original key") && advice.contains("Show in Finder"))
      #expect(!advice.contains("Trash"))
      let busy = try InstanceLock(folder: entry.folder)
      #expect(throws: PlayerError.self) { try check(entry) }
      busy.unlock()

      let pending = try tools.update(first.id, images: images, release: release).after
      #expect(throws: PlayerError.self) { try check(entry) }
      let current = try #require(store.entries().first)
      #expect(try check(current) == pending.state)
      #expect(try store.record(of: first.id).record == pending.record)
      let aside = try #require(try store.setAside(entry.folder))
      #expect(throws: PlayerError.self) { try check(current) }
      #expect(throws: PlayerError.self) { try check(try #require(store.entries().first)) }
      // Even a replacement with a byte-for-byte copy of the record is stale.
      try PlayerPaths.privateDirectory(entry.folder)
      try pending.record.write(in: entry.folder)
      #expect(!current.stillPresent())
      #expect(throws: PlayerError.self) { try check(current) }
      #expect(FileManager.default.fileExists(atPath: aside.path))
    }
  }

  @Test func onlyAnUnstartedMatchingDownloadCanBePickedWithoutDisks() throws {
    try withInstance { tools, first, _, release in
      let store = tools.store
      let next = InstanceRecord.Release(release)
      let blank = try store.create(release: next)
      let entry = try #require(store.entries().first { $0.instance == blank.id })
      func check(_ entry: InstanceEntry, _ package: InstanceRecord.Release?) throws -> InstanceState {
        try tools.validateSelection(
          entry, boot: .green(key: release.android.avbKeySha256), canChooseKey: true,
          downloaded: package)
      }
      #expect(throws: PlayerError.self) { try check(entry, first.release) }
      #expect(throws: PlayerError.self) { try check(entry, nil) }
      #expect(try check(entry, next).kind == .none)
      #expect(throws: PlayerError.self) {
        try tools.snapshot(of: blank.id, holding: nil, missingDisks: .refuse)
      }
      #expect(try store.record(of: blank.id).record == blank)

      let legacy = store.directory(UUID())
      try PlayerPaths.privateDirectory(legacy)
      let old = try #require(store.entries().first { $0.folder == legacy })
      #expect(throws: PlayerError.self) { try check(old, next) }
      let disk = legacy.appending(path: "userdata.img")
      try Data("preserved".utf8).write(to: disk)
      let oldLayout = #expect(throws: PlayerError.self) { try check(old, next) }
      #expect(oldLayout?.message.contains("older layout") == true)
      #expect(oldLayout?.offersRemoval == true)
      #expect(try String(contentsOf: disk, encoding: .utf8) == "preserved")
      #expect(try InstanceRecord.read(in: legacy) == nil)
    }
  }

  @Test func readingAnEmptyInstanceLeavesItsSavedRecordAlone() throws {
    try withInstance { tools, first, _, release in
      let store = tools.store
      var blank = try store.create(release: first.release)
      let folder = store.directory(blank.id)
      let file = folder.appending(path: InstanceRecord.fileName)
      blank.waiting = InstanceRecord.Release(release)
      try blank.write(in: folder)
      let saved = try Data(contentsOf: file)

      // The library refreshes before a launcher asks and after the person cancels.
      for _ in 0..<2 {
        let read = try tools.snapshot(of: blank.id)
        #expect(read.state.kind == .none)
        #expect(read.record.waiting == nil)
        #expect(try Data(contentsOf: file) == saved)
      }

      try FileManager.default.removeItem(at: file)
      #expect(try tools.snapshot(of: blank.id).state.kind == .none)
      #expect(try InstanceRecord.read(in: folder) == nil)
    }
  }

  @Test func aLauncherAsksBeforeRewritingTheRecordForAnEmptyDisk() throws {
    try withInstance { tools, first, _, release in
      let store = tools.store
      let existing = try tools.snapshot(of: first.id, holding: nil, missingDisks: .ask)
      #expect(existing.state.kind == .confirmed)

      var blank = try store.create(release: first.release)
      let folder = store.directory(blank.id)
      blank.waiting = InstanceRecord.Release(release)
      try blank.write(in: folder)
      let lock = try InstanceLock(folder: folder)
      defer { lock.unlock() }
      #expect(throws: InstanceTools.NeedsDiskConfirmation.self) {
        try tools.snapshot(of: blank.id, holding: lock, missingDisks: .ask)
      }
      #expect(try store.record(of: blank.id).record == blank)
      let agreed = try tools.snapshot(of: blank.id, holding: lock)
      #expect(agreed.state.kind == .none)
      #expect(agreed.record.waiting == nil)
      #expect(throws: PlayerError.self) { try InstanceEngine.requireImages(in: folder) }
      #expect(try store.record(of: blank.id).record == blank)

      // A setting saved while checking the images must survive the first start.
      try store.save(true, as: "camera", of: blank.id)
      let installed = try tools.willInstall(blank.release, in: agreed)
      #expect(installed.record.waiting == nil)
      #expect(installed.record.setting("camera", as: Bool.self) == true)
      #expect(try store.record(of: blank.id).record == installed.record)
    }
  }

  @Test func diskConfirmationStaysWithTheFolderThatWasChecked() throws {
    try withInstance { tools, first, _, release in
      let files = FileManager.default
      let store = tools.store
      var blank = try store.create(release: first.release)
      let folder = store.directory(blank.id)
      blank.waiting = InstanceRecord.Release(release)
      try blank.write(in: folder)
      let lock = try InstanceLock(folder: folder)
      let question = #expect(throws: InstanceTools.NeedsDiskConfirmation.self) {
        try tools.snapshot(of: blank.id, holding: lock, missingDisks: .ask)
      }
      let asked = try #require(question?.folder)
      lock.unlock()
      // The person can still manage the folder while the question is open.
      try InstanceLock(folder: folder, checking: asked).unlock()
      let saved = store.support.appending(path: "Original")
      try files.moveItem(at: folder, to: saved)
      #expect(throws: PlayerError.self) { try asked.check(folder) }
      try PlayerPaths.privateDirectory(folder)
      try blank.write(in: folder)
      let failure = #expect(throws: PlayerError.self) {
        try InstanceLock(folder: folder, checking: asked)
      }
      #expect(failure?.message.contains("same Android folder") == true)
      #expect(try files.contentsOfDirectory(atPath: folder.path) == [InstanceRecord.fileName])
      #expect(try InstanceRecord.read(in: folder) == blank)

      // Also check a replacement after taking the lock, before the next write.
      let replacement = store.support.appending(path: "Replacement")
      try files.moveItem(at: folder, to: replacement)
      try files.moveItem(at: saved, to: folder)
      let retry = try InstanceLock(folder: folder, checking: asked)
      defer { retry.unlock() }
      try files.moveItem(at: folder, to: saved)
      try files.moveItem(at: replacement, to: folder)
      #expect(throws: PlayerError.self) { try tools.snapshot(of: blank.id, holding: retry) }
      #expect(try InstanceRecord.read(in: folder) == blank)
    }
  }

  @Test func onlyValidatedSetupCreatesAMissingRecord() throws {
    try withInstance { tools, first, _, release in
      let store = tools.store
      let id = UUID()
      let folder = store.directory(id)
      try PlayerPaths.privateDirectory(folder)
      let lock = try InstanceLock(folder: folder)
      defer { lock.unlock() }
      let read = try tools.snapshot(of: id, holding: lock)
      #expect(try InstanceRecord.read(in: folder) == nil)
      #expect(throws: PlayerError.self) { try InstanceEngine.requireImages(in: folder) }
      #expect(try InstanceRecord.read(in: folder) == nil)
      let installed = try tools.willInstall(first.release, in: read)
      #expect(installed.record.release == first.release)
      #expect(try InstanceRecord.read(in: folder) == installed.record)

      // A stale plan must not replace a release selected in the meantime.
      #expect(throws: PlayerError.self) {
        try tools.willInstall(InstanceRecord.Release(release), in: read)
      }
      #expect(try InstanceRecord.read(in: folder) == installed.record)
    }
  }

  @Test func failedPreparationCanDiscardItsOwnFirstReleaseNote() throws {
    try withInstance { tools, first, _, release in
      let store = tools.store
      for change in ["none", "setting", "other release", "unknown field", "engine log"] {
        var made = try store.create(release: nil)
        let before = try tools.snapshot(of: made.id)
        #expect(before.state.kind == .none)
        let folder = before.folder
        let file = folder.appending(path: InstanceRecord.fileName)
        if change == "setting" { try store.save(true, as: "camera", of: made.id) }
        let planned = try tools.willInstall(InstanceRecord.Release(release), in: before)
        made.release = planned.record.release
        switch change {
        case "other release":
          try InstanceRecord.update(in: folder) { $0.release = first.release }
        case "unknown field":
          var fields = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
          fields["futureSetting"] = true
          try JSONSerialization.data(withJSONObject: fields).write(to: file)
        case "engine log":
          try Data().write(to: folder.appending(path: "engine.log"))
        default: break
        }
        let saved = try Data(contentsOf: file)
        store.discardUnstarted(made)
        if change == "none" {
          #expect(!FileManager.default.fileExists(atPath: folder.path))
        } else {
          #expect(try Data(contentsOf: file) == saved)
        }
      }
    }
  }

  @Test func anInstanceBelowTheMinimumCanUpdateButCannotGoBack() throws {
    try withInstance { tools, first, images, release in
      let key = try Data(contentsOf: tools.store.support.appending(path: "key"))
      func signed(_ minimum: Int) throws -> InstanceTools {
        try InstanceTools(
          binary: tools.engine.binary, boot: .release(key, minimumRollback: minimum),
          store: tools.store)
      }
      let rejected = try signed(1003).update(first.id, images: images, release: release)
      #expect(rejected.refusal?.status == 78 && rejected.refusal?.word == "rollback")
      #expect(rejected.after.state.kind == .confirmed && rejected.after.record == first)
      let app = try signed(1002)
      let before = try app.snapshot(of: first.id)
      #expect(before.confirmedBelowMinimum)
      #expect(UpdateText.beforeUpdate(confirmedBelowMinimum: before.confirmedBelowMinimum).contains("can't go back"))
      #expect(try !signed(1001).snapshot(of: first.id).confirmedBelowMinimum)
      let installed = try app.update(first.id, images: images, release: release)
      #expect(installed.refusal == nil && installed.after.state.kind == .pending)
      #expect(installed.after.confirmedBelowMinimum)
      var flow = UpdateFlow()
      _ = flow.handle(.read(installed.after))
      _ = flow.handle(.started(UUID()))
      #expect(flow.waiting?.previousTooOld == true)
      #expect(flow.handle(.goBack).isEmpty && flow.running)
      let failure = EngineRefusal(status: 78, subject: "verified boot", word: "rollback")
      let exit = UpdateFlow.Event.exited(failure, stop: nil, androidRan: false, state: installed.after.state)
      #expect(flow.handle(exit) == [.ask(.verification)])
      #expect(flow.handle(.chose(.goBack)).isEmpty)
      let current = try #require(installed.after.state.current?.number)
      let blocked = try app.revert(first.id, automatic: false, current: current)
      let refusal = try #require(blocked.refusal)
      #expect(refusal.status == 78 && refusal.word == "rollback")
      #expect(UpdateText.notice(.cannotGoBack(refusal)).contains("too old"))
      #expect(UpdateText.notice(.cannotGoBack(refusal)).contains("restore the whole instance"))
      #expect(blocked.after == installed.after)
      #expect(try tools.store.record(of: first.id).record == installed.after.record)
      let allowed = try signed(1001).revert(first.id, automatic: false, current: current)
      #expect(allowed.refusal == nil && allowed.after.record.release == first.release)
      #expect(!allowed.after.confirmedBelowMinimum)
    }
  }

  @Test func goingBackCannotRestoreAccessibilityAfterAnUnseenRevocation() async throws {
    for automatic in [true, false] {
      try await withTemporaryFolder { root in
        let (tools, first, images, release) = try prepareInstance(in: root)
        let id = first.id
        let suite = UUID().uuidString
        let defaults = try #require(testDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
        let permission = try await MainActor.run {
          let permission = AccessibilityConsent(managedInstance: id, defaults: try #require(testDefaults(suiteName: suite)))
          let attempt = permission.begin()
          try #require(permission.check(old, attempt: attempt) == .ask)
          permission.answer(true, attempt: attempt)
          try #require(permission.ready(attempt: attempt))
          permission.invalidate()
          return permission
        }

        let installed = try tools.update(id, images: images, release: release)
        let current = try #require(installed.after.state.current?.number)
        if !automatic {
          // The guest ran and turned the service off, but the Mac lost the connection.
          let marker = tools.store.directory(id).appending(path: "disks-\(current)/started")
          try Data().write(to: marker)
          let guarded = try tools.revert(id, automatic: true, current: current, defaults: defaults)
          #expect(guarded.refusal?.word == "not-unused")
          #expect(await permission.canTurnOff)
          #expect(throws: PlayerError.self) {
            try tools.revert(id, automatic: false, current: current + 1, defaults: defaults)
          }
          #expect(await permission.canTurnOff)
          // A rejected rollback with the original disks still pending preserves the choice.
          let keyData = try Data(contentsOf: tools.store.support.appending(path: "key"))
          let restricted = try InstanceTools(
            binary: tools.engine.binary, boot: .release(keyData, minimumRollback: 1002),
            store: tools.store)
          let refused = try restricted.revert(id, automatic: false, current: current, defaults: defaults)
          #expect(refused.refusal?.word == "rollback")
          #expect(refused.after.state.current == installed.after.state.current)
          #expect(await permission.canTurnOff)
        }
        let back = try tools.revert(id, automatic: automatic, current: current, defaults: defaults)
        try #require(back.refusal == nil && back.after.state.kind == .confirmed)
        await MainActor.run {
          let restored = AccessibilityConsent(
            managedInstance: id, defaults: testDefaults(suiteName: suite)!)
          let expected: AccessibilityConsent.Decision = automatic ? .allowed : .denied
          #expect(restored.check(old, attempt: restored.begin()) == expected)
          #expect(restored.grant == nil)
        }
      }
    }
  }

  @Test(arguments: [true, false])
  func onlyAConfirmedRefusalRestoresSharingOnUnchangedDisks(signalled: Bool) async throws {
    let (engine, folder) = try engine(
      """
      case "$1" in
        --features) echo 'instance-state verified-boot updates-in-place' ;;
        state) echo '\(InstanceStateTests.pending(attempts: 1)) started=yes' ;;
        update) \(signalled ? "kill -9 $$" : "echo 'error: update: io: failed' >&2; exit 80") ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let id = try store.create(release: nil).id
    let tools = try InstanceTools(binary: engine.binary, boot: .release(Data([1])), store: store)
    let guest = GuestAccessibilityStatus(instance: UUID(), revision: UUID(), revoked: false)
    let key = "accessibilitySharing.\(id).\(guest.instance)"
    let suite = UUID().uuidString
    let defaults = try #require(testDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(guest.revision.uuidString, forKey: key)
    let result = try tools.revert(id, automatic: false, current: 2, defaults: defaults)
    try #require(result.refusal?.status == (signalled ? -1 : 80))
    await MainActor.run {
      let access = AccessibilityConsent(managedInstance: id, defaults: testDefaults(suiteName: suite)!)
      #expect(access.check(guest, attempt: access.begin()) == (signalled ? .denied : .allowed))
    }
  }

  @Test func aVerifiedPackageRecoversThePendingReleaseAfterRecordLoss() throws {
    try withInstance { tools, first, images, release in
      let folder = tools.store.directory(first.id)
      let result = try tools.update(first.id, images: images, release: release)
      #expect(result.refusal == nil)
      let expected = InstanceRecord.Release(release)
      try FileManager.default.removeItem(at: folder.appending(path: InstanceRecord.fileName))

      let lost = try tools.snapshot(of: first.id, known: [TestRelease.make(3)])
      #expect(lost.id == first.id && lost.state.kind == .pending && lost.pendingFingerprint == nil)
      #expect(lost.record.release == nil && lost.record.waiting == nil)
      let found = try tools.snapshot(of: first.id, known: [expected])
      #expect(found.pendingFingerprint == release.android.fingerprint)
      #expect(try InstanceRecord.read(in: folder)?.waiting == expected)

      // The label alone cannot make facts from a different release correct.
      let stale = InstanceRecord.Release(
        version: expected.version, sequence: expected.sequence, identity: expected.identity,
        android: TestRelease.make(3).android)
      try InstanceRecord.update(in: folder) { $0.waiting = stale }
      #expect(try tools.snapshot(of: first.id).pendingFingerprint == nil)
      let repaired = try tools.snapshot(of: first.id, known: [expected])
      #expect(repaired == found)
      #expect(try InstanceRecord.read(in: folder)?.waiting == expected)
    }
  }

  @Test func maintenanceTargetsOneInstanceAndOnePendingUpdate() throws {
    try withInstance { tools, first, images, release in
      let store = tools.store
      let id = first.id
      let folder = store.directory(id)
      let other = try store.create(release: nil)
      try InstanceRecord.update(in: folder) { $0.name = other.name }
      let otherLock = try InstanceLock(folder: store.directory(other.id))
      defer { withExtendedLifetime(otherLock) {} }
      let running = try InstanceLock(folder: folder)
      #expect(throws: PlayerError.self) { try tools.update(id, images: images, release: release) }
      #expect(throws: PlayerError.self) { try tools.selectForFirstStart(release, of: id) }
      #expect(try tools.snapshot(of: id).state.kind == .confirmed)
      running.unlock()
      // A late connection task still owns its copy of the plan.
      defer { withExtendedLifetime(running) {} }
      #expect(throws: PlayerError.self) { try tools.selectForFirstStart(release, of: id) }
      #expect(try store.record(of: id).record.release == first.release)
      let updated = try tools.update(id, images: images, release: release)
      #expect(updated.refusal == nil)
      let waiting = updated.after
      #expect(waiting.id == id && waiting.state.kind == .pending)
      #expect(waiting.record.release == first.release)
      #expect(waiting.record.waiting == InstanceRecord.Release(release))
      let current = try #require(waiting.state.current?.number)
      let locked = try InstanceLock(folder: folder)
      #expect(throws: PlayerError.self) { try tools.revert(id, automatic: false, current: current) }
      locked.unlock()
      #expect(throws: PlayerError.self) { try tools.revert(id, automatic: false, current: current + 1) }
      #expect(throws: PlayerError.self) { try tools.update(id, images: images, release: release) }
      #expect(try store.record(of: id).record == waiting.record)
      let back = try tools.revert(id, automatic: false, current: current)
      #expect(back.refusal == nil && back.after.state.kind == .confirmed)
      #expect(back.after.id == id && back.after.record.release == first.release)
      #expect(back.after.record.waiting == nil)
      #expect(back.after.record.wentBack?.identity == release.identity)
      #expect(back.after.record.wentBack?.automatic == false)
      #expect(try store.record(of: other.id).record == other)
      #expect(!FileManager.default.fileExists(atPath: store.support.appending(path: "Manager.lock").path))
    }
  }

  @Test func aCancelledFirstStartLeavesTheReleaseUnselected() async throws {
    let (engine, folder) = try engine("""
      case "$1" in
        --features) echo 'instance-state' ;;
        state) echo 'state=none' ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let blank = try store.create(release: nil)
    let tools = try InstanceTools(binary: engine.binary, boot: .developer, store: store)
    let lock = try InstanceLock(folder: store.directory(blank.id))
    defer { lock.unlock() }
    let before = try tools.snapshot(of: blank.id, holding: lock)
    let install = Task.detached(executorPreference: OwnThreadExecutor.shared) {
      withUnsafeCurrentTask { $0?.cancel() }
      return try tools.willInstall(TestRelease.make(2), in: before, checking: lock.directory)
    }
    let result = try await bounded { await install.result }
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(try InstanceRecord.read(in: before.folder) == blank)
  }

  @Test(arguments: [InstanceTools.CompletedChange?.none, .update, .revert])
  func cancellationPreservesOnlyCommandRecovery(_ change: InstanceTools.CompletedChange?) async throws {
    let (engine, folder) = try engine("""
      case "$1" in
        --features) echo 'instance-state' ;;
        state) echo 'state=confirmed current=1 boot=orange' ;;
      esac
      """)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = InstanceStore(support: folder.appending(path: "Support"))
    let record = try store.create(release: TestRelease.make(1))
    let tools = try InstanceTools(binary: engine.binary, boot: .developer, store: store)
    let instance = store.directory(record.id)
    let lock = try InstanceLock(folder: instance)
    let read = Task.detached(executorPreference: OwnThreadExecutor.shared) {
      try tools.snapshot(of: record.id, holding: lock, after: change) { engine, folder in
        let state = try engine.state(of: folder)
        // The helper exited in the last poll, just as the caller cancelled.
        withUnsafeCurrentTask { $0?.cancel() }
        return state
      }
    }
    let result = try await bounded { await read.result }
    if change == nil {
      #expect(throws: CancellationError.self) { try result.get() }
      #expect(try InstanceRecord.read(in: instance) == record)
      #expect(try tools.snapshot(of: record.id, holding: lock).record.release == nil)
    } else {
      let after = try result.get()
      #expect(after.record.release == nil)
      #expect(try InstanceRecord.read(in: instance) == after.record)
    }
  }

  @Test func aStateReadCannotUndoTheUpdatersRecord() throws {
    try withInstance { tools, first, _, release in
      let folder = tools.store.directory(first.id)
      let previous = try InstanceLock(folder: folder)
      previous.unlock()
      let updating = try InstanceLock(folder: folder)
      let waiting = InstanceRecord.Release(release)
      try InstanceRecord.update(in: folder) { $0.waiting = waiting }
      // The manifest still says confirmed until the engine has copied the disks.
      #expect(try tools.snapshot(of: first.id).state.kind == .confirmed)
      _ = try tools.snapshot(of: first.id, holding: previous)
      #expect(try InstanceRecord.read(in: folder)?.waiting == waiting)
      updating.unlock()
      // After an interrupted update a fresh read reconciles the record.
      #expect(try tools.snapshot(of: first.id).record == first)
      #expect(try InstanceRecord.read(in: folder) == first)
    }
  }

  @Test func updateRefusalsLeaveTheReleaseAndSettingsIntact() throws {
    try withInstance { tools, first, images, release in
      let id = first.id
      let folder = tools.store.directory(id)
      try tools.store.save(true, as: "setting", of: id)
      let before = try tools.store.record(of: id).record
      let facts = release.android
      func offered(
        key: String? = nil, sequence: Int = 2, rollback: Int? = nil, patch: String? = nil
      ) -> ImageRelease {
        ImageRelease(
          version: "2", sequence: sequence, identity: release.identity, hashes: [:],
          android: AndroidFacts(
            avbKeySha256: key ?? facts.avbKeySha256, fingerprint: facts.fingerprint,
            rollbackIndex: rollback ?? facts.rollbackIndex,
            securityPatch: .init(
              system: patch ?? facts.securityPatch.system, vendor: facts.securityPatch.vendor,
              boot: facts.securityPatch.boot)), minimumReplaceableSequence: 1)
      }
      for (candidate, reason) in [
        (offered(key: TestRelease.key), UpdateDecision.Refusal.otherKey),
        (offered(sequence: 1), .notNewer), (offered(rollback: 999), .older),
        (offered(patch: "2026-11-05"), .older),
      ] {
        let error = #expect(throws: PlayerError.self) {
          try tools.update(id, images: images, release: candidate)
        }
        #expect(error?.message == reason.explanation)
      }
      #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "engine.log").path))
      try Data("behaviour=unsigned".utf8).write(to: images.appending(path: "init_boot.img"))
      let result = try tools.update(id, images: images, release: release)
      #expect(result.refusal?.status == 78 && result.refusal?.word == "signature")
      #expect(result.after.state.kind == .confirmed)
      #expect(try InstanceRecord.read(in: folder) == before)
    }
  }

  @Test func aMissingSystemFolderDoesNotListEveryFileAsDamaged() throws {
    let (_, folder) = try engine("exit 0")
    defer { try? FileManager.default.removeItem(at: folder) }
    for download in [false, true] {
      let failure = #expect(throws: PlayerError.self) {
        try InstanceEngine.requireImages(in: folder.appending(path: "missing"), canDownload: download)
      }
      let message = try #require(failure?.message)
      #expect(message.contains("can’t find the folder"))
      #expect(!message.contains(".img"))
      #expect(message.contains("download Android again") == download)
      #expect(message.contains("choose a folder") == !download)
    }
  }

  @Test func incompleteSystemImagesNeverReachAnUpdate() throws {
    try withInstance { tools, first, images, release in
      let files = FileManager.default
      try files.removeItem(at: images.appending(path: "userdata.img"))
      try InstanceEngine.requireImages(in: images)
      let image = images.appending(path: "super.img")
      try files.removeItem(at: image)
      for kind in ["missing", "empty", "directory", "link"] {
        switch kind {
        case "empty": try Data().write(to: image)
        case "directory": try files.createDirectory(at: image, withIntermediateDirectories: false)
        case "link": try files.createSymbolicLink(at: image, withDestinationURL: images.appending(path: "boot.img"))
        default: break
        }
        let error = #expect(throws: PlayerError.self) {
          try tools.update(first.id, images: images, release: release)
        }
        #expect(error?.message.contains("missing or damaged (super.img)") == true)
        #expect(error?.message.contains("download Android again") == true)
        let manual = #expect(throws: PlayerError.self) {
          try InstanceEngine.requireImages(in: images)
        }
        #expect(manual?.message.contains("choose a folder with all eight system files") == true)
        #expect(manual?.message.contains("download") == false)
        #expect(try tools.store.record(of: first.id).record == first)
        if kind != "missing" { try files.removeItem(at: image) }
      }
      let folder = tools.store.directory(first.id)
      #expect(!files.fileExists(atPath: folder.appending(path: "engine.log").path))
    }
  }

  @Test func labelsKeepToTheEnginesAlphabet() {
    #expect(InstanceEngine.label(String(repeating: "a9", count: 32)) != nil)
    #expect(InstanceEngine.label("Build_1.2-rc") == "Build_1.2-rc")
    for text in [nil, "", "two words", "ä", String(repeating: "a", count: 129), "a/b"] {
      #expect(InstanceEngine.label(text) == nil)
    }
  }
}
