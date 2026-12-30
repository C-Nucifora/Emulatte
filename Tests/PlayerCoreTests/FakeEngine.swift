import EngineClient
import Foundation

@testable import PlayerCore

/// The engine's half of "Instances and updates", in memory. It keeps the rules
/// that the app relies on: one folder per release, `attempts`, the exit codes
/// and the answers to `update-confirm`.
struct FakeEngine {
  /// What a release does when the engine starts it.
  enum Behaviour: Equatable {
    /// Sends every milestone, is unlocked and answers with its fingerprint.
    case boots
    /// The same, from an image that sends no milestones.
    case bootsSilently
    /// Finishes booting and waits at the lock screen.
    case staysLocked
    /// Starts init and gets no further.
    case hangs
    /// Fails verification before Android runs. Exit 78 with this word.
    case failsCheck(String)
    /// Android runs and the engine ends with this status.
    case crashes(Int32)
    /// The engine ends before Android runs, so `attempts` stays.
    case failsEarly(Int32)
    /// Android asks to erase its data.
    case erases
    /// Answers with another fingerprint than the release says.
    case answersAs(String)
  }

  struct Images: Equatable {
    var label: String
    var fingerprint: String
    var patch = "2026-12-05"
    var key = TestRelease.key
    var behaviour = Behaviour.boots
    var started = false
  }

  var folders: [Int: Images] = [:]
  private var nextNumber = 1
  var current: Int?
  var previous: Int?
  var attempts = 0
  var running = false
  var canClone = true
  var hasSpace = true
  var developer = false
  var reportsStarted = true
  var supportsGuardedRevert = true
  /// How many confirms fail with `not saved` before one works.
  var unsavedConfirms = 0
  var deleted: [Int] = []

  var state: InstanceState {
    func disks(_ number: Int?) -> InstanceState.Disks? {
      number.map { .init(number: $0, label: folders[$0]?.label, vbmeta: nil) }
    }
    guard let current, let images = folders[current] else { return InstanceState(kind: .none) }
    return InstanceState(
      kind: previous == nil ? .confirmed : .pending, current: disks(current),
      previous: disks(previous), attempts: previous == nil ? 0 : attempts,
      android: developer
        ? nil : .init(version: "17", patch: .init(system: images.patch, vendor: images.patch, boot: images.patch)),
      rollback: developer ? nil : 1, boot: developer ? .orange : .green(key: TestRelease.key),
      dataSize: 64 << 30, canClone: canClone,
      started: previous != nil && reportsStarted ? images.started : nil)
  }

  private func refusal(_ status: Int32, _ subject: String, _ word: String) -> EngineRefusal {
    EngineRefusal(status: status, subject: subject, word: word, reason: "a reason for people")
  }

  /// `cuttlefish`. Nil means that Android runs.
  mutating func start(_ images: Images? = nil) -> EngineRefusal? {
    guard !running else { return refusal(81, "instance", "busy") }
    if current == nil, let images {
      let number = nextNumber
      nextNumber += 1
      if case .failsCheck(let word) = images.behaviour { return refusal(78, "verified boot", word) }
      folders[number] = images
      current = number
    }
    guard let current, let images = folders[current] else {
      return EngineRefusal(status: 1, lastError: nil)
    }
    switch images.behaviour {
    case .failsCheck(let word): return refusal(78, "verified boot", word)
    case .failsEarly(let status): return EngineRefusal(status: status, lastError: nil)
    default: break
    }
    folders[current]?.started = true
    if previous != nil { attempts += 1 }
    switch images.behaviour {
    case .crashes(let status): return EngineRefusal(status: status, lastError: nil)
    case .erases: return refusal(previous == nil ? 76 : 82, "android", "wipe")
    default:
      running = true
      return nil
    }
  }

  /// A stop that somebody asked for. It doesn't count as an attempt.
  mutating func stop() -> EngineRefusal {
    if running, previous != nil { attempts -= 1 }
    running = false
    return EngineRefusal(status: 0, lastError: nil)
  }

  mutating func update(_ images: Images) -> EngineRefusal? {
    guard !running else { return refusal(81, "instance", "busy") }
    guard let current, let old = folders[current] else { return refusal(81, "instance", "none") }
    guard previous == nil else { return refusal(80, "update", "pending") }
    guard !developer else { return refusal(80, "update", "developer") }
    guard canClone else { return refusal(80, "update", "no-clone") }
    guard images.key == TestRelease.key else { return EngineRefusal(status: 79, lastError: nil) }
    let next = nextNumber
    nextNumber += 1
    if case .failsCheck(let word) = images.behaviour, word == "signature" {
      return refusal(78, "verified boot", word)
    }
    guard images.patch >= old.patch else { return refusal(80, "update", "older") }
    guard hasSpace else { return refusal(80, "update", "no-space") }
    folders[next] = images
    previous = current
    self.current = next
    attempts = 0
    return nil
  }

  mutating func revert(ifUnstarted: Int? = nil) -> EngineRefusal? {
    guard !running else { return refusal(81, "instance", "busy") }
    guard let current, let previous else { return refusal(80, "update", "not-pending") }
    if let ifUnstarted {
      guard supportsGuardedRevert, current == ifUnstarted, folders[current]?.started == false,
        attempts == 0 else { return refusal(80, "update", "not-unused") }
    }
    if case .failsCheck(let word) = folders[previous]?.behaviour {
      return refusal(78, "verified boot", word)
    }
    folders[current] = nil
    deleted.append(current)
    self.current = previous
    self.previous = nil
    attempts = 0
    return nil
  }

  mutating func confirm(_ number: Int) -> ConfirmAnswer {
    func rejected(_ reason: String) -> ConfirmAnswer {
      ConfirmAnswer(.failure(.rejected(command: "update-confirm \(number)", reason: reason)))
    }
    guard running else { return ConfirmAnswer(.failure(.disconnected)) }
    guard number == current else { return rejected("the current disks are \(current ?? 0)") }
    guard let previous else { return .confirmed }
    if unsavedConfirms > 0 {
      unsavedConfirms -= 1
      return rejected("not saved: No space left on device")
    }
    folders[previous] = nil
    deleted.append(previous)
    self.previous = nil
    attempts = 0
    return .confirmed
  }
}

/// Does what the flow answers, as the app would, against the fake engine.
struct UpdateHarness {
  var engine = FakeEngine()
  var flow = UpdateFlow()
  var record = InstanceRecord(name: "Android")
  var told: [UpdateFlow.Notice] = []
  var asked: [UpdateFlow.Question] = []
  var starts = 0
  var confirms = 0
  var reverts = 0

  static func images(_ release: InstanceRecord.Release, _ behaviour: FakeEngine.Behaviour = .boots)
    -> FakeEngine.Images
  {
    FakeEngine.Images(
      label: release.identity, fingerprint: release.android.fingerprint,
      patch: release.android.securityPatch.system, behaviour: behaviour)
  }

  /// An instance that runs release 1, stopped.
  init() {
    let first = TestRelease.make(1)
    record.release = first
    _ = engine.start(Self.images(first))
    _ = engine.stop()
    read()
  }

  /// Runs `update` as the app does: the record first, then the engine, then `state`.
  mutating func update(to release: InstanceRecord.Release, _ behaviour: FakeEngine.Behaviour = .boots)
    -> EngineRefusal?
  {
    record.waiting = release
    let refusal = engine.update(Self.images(release, behaviour))
    read()
    return refusal
  }

  /// A new launch of the app, which remembers nothing but its record.
  mutating func relaunch(known: [InstanceRecord.Release] = []) {
    flow = UpdateFlow()
    engine.running = false
    read(known: known)
  }

  var snapshot: InstanceSnapshot {
    var features: Set<String> = [EngineWord.instanceState, EngineWord.updatesInPlace]
    if engine.supportsGuardedRevert { features.insert(EngineWord.guardedRevert) }
    return InstanceSnapshot(
      folder: URL(filePath: "/Instances").appending(path: record.id.uuidString),
      record: record, state: engine.state, engine: features,
      developerEngine: engine.developer)
  }

  mutating func read(known: [InstanceRecord.Release] = []) {
    record.follow(engine.state, known: known)
    send(.read(snapshot))
  }

  mutating func answer(_ fingerprint: String) {
    guard let attempt = flow.attempt else { return }
    send(.answered(fingerprint: fingerprint, attempt: attempt))
  }

  mutating func send(_ event: UpdateFlow.Event) {
    for action in flow.handle(event) { perform(action) }
  }

  mutating func start() {
    starts += 1
    let behaviour = engine.current.flatMap { engine.folders[$0]?.behaviour }
    if let refusal = engine.start() {
      var ran = false
      if case .crashes = behaviour { ran = true }
      send(.exited(refusal, stop: nil, androidRan: ran, state: engine.state))
      return
    }
    send(.started(UUID()))
    guard let images = engine.current.flatMap({ engine.folders[$0] }) else { return }
    switch images.behaviour {
    case .boots:
      for milestone in [BootMilestones.start, .data, .boot, .unlock] { send(.milestone(milestone)) }
      answer(images.fingerprint)
    case .bootsSilently: answer(images.fingerprint)
    case .staysLocked:
      for milestone in [BootMilestones.start, .data, .boot] { send(.milestone(milestone)) }
    case .hangs: send(.milestone(.start))
    case .answersAs(let fingerprint):
      for milestone in [BootMilestones.start, .data, .unlock, .boot] { send(.milestone(milestone)) }
      answer(fingerprint)
    default: break
    }
  }

  private mutating func perform(_ action: UpdateFlow.Action) {
    switch action {
    case .start: start()
    case .stop:
      let exit = engine.stop()
      send(.exited(exit, stop: .requested, androidRan: true, state: engine.state))
    case .stopForReplacement:
      let exit = engine.stop()
      send(.exited(exit, stop: .replaced, androidRan: true, state: engine.state))
    case .revert(let automatic):
      reverts += 1
      let refusal = engine.revert(ifUnstarted: automatic ? flow.waiting?.current : nil)
      record.follow(engine.state)
      send(.reverted(refusal, state: engine.state))
    case .confirmAgain(let attempt):
      send(.retry(attempt))
    case .confirm(let attempt):
      guard attempt == flow.attempt else { return }
      confirms += 1
      send(.confirm(engine.confirm(attempt.current), attempt: attempt))
    case .readState: read()
    case .ask(let question): asked.append(question)
    case .tell(let notice): told.append(notice)
    }
  }
}
