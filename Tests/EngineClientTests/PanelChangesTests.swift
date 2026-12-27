import Synchronization
import Testing

@testable import EngineClient

/// The way of a display from the engine to Android's list, with the socket in it that
/// loses events when many displays change at once.
@Suite("Changing panels without losing any", .timeLimit(.minutes(1)))
struct PanelChangesTests {
  private typealias Size = PanelChanges.Size

  /// Modelled on the image's composer patch, SurfaceFlinger's `EventThread` and the
  /// system server's `LocalDisplayAdapter`, as read in Android 17. Each step, the
  /// composer looks at the engine once and the system server handles one event.
  ///
  /// It leaves out what only the lab can show: the real size of the socket in the
  /// guest, other events in it, how long the system server takes, changes that SurfaceFlinger
  /// joins, windows and pictures in a display, and an engine that refuses or stalls.
  private final class Android: Sendable {
    struct State {
      var engine: [Int: Size] = [:]
      var composer: [Int: Size] = [:]
      /// SurfaceFlinger's own token for each display. A new connection gets a new one.
      var tokens: [Int: Int] = [:]
      var lastToken = 0
      var socket: [(port: Int, connected: Bool)] = []
      var listed: [Int: (size: Size, token: Int)] = [:]
      var dropped = 0
      var steps = 0
      /// Steps that the system server needs for one event.
      var slowness = 1
      var isDeaf = false
      /// The guest service doesn't answer.
      var isSilent = false
      var turnIsTaken = false
      var turns = 0
      /// The name in the lock changes with every look, and nobody lets go.
      var churns = false
      var hasNoLock = false
      var heardMoves = 0
      var sent: [EngineCommand] = []

      mutating func post(_ port: Int, _ connected: Bool) {
        if socket.count < 7, !isDeaf { socket.append((port, connected)) } else { dropped += 1 }
      }
      mutating func step() {
        steps += 1
        for port in 1...15 where engine[port] != composer[port] {
          if engine[port] == nil {
            tokens[port] = nil
          } else if composer[port] == nil {
            lastToken += 1
            tokens[port] = lastToken
          }
          composer[port] = engine[port]
          post(port, engine[port] != nil)
        }
        guard !socket.isEmpty, steps.isMultiple(of: slowness) else { return }
        let (port, connected) = socket.removeFirst()
        if !connected {
          listed[port] = nil
        } else if let size = composer[port], let token = tokens[port] {
          // One that it has already keeps its token.
          listed[port] = (size, listed[port]?.token ?? token)
        }
      }
      func showsPicture(_ port: Int) -> Bool {
        tokens[port] != nil && listed[port]?.token == tokens[port]
      }
    }
    let state: Mutex<State>
    let time: StepClock
    /// One for each command that arrives.
    let commands: AsyncStream<Void>
    private let command: AsyncStream<Void>.Continuation

    init() {
      state = Mutex(State())
      (commands, command) = AsyncStream.makeStream()
      let me = Weak()
      time = StepClock(step: PanelChanges.interval) { me.android?.state.withLock { $0.step() } }
      me.android = self
    }
    private final class Weak: Sendable {
      private let held = Mutex<WeakAndroid>(WeakAndroid())
      var android: Android? {
        get { held.withLock { $0.android } }
        set { held.withLock { $0.android = newValue } }
      }
    }
    private struct WeakAndroid { weak var android: Android? }

    final class Turn: Sendable {
      let android: Android
      init(_ android: Android) { self.android = android }
      deinit { android.state.withLock { $0.turnIsTaken = false } }
    }

    func changes() -> PanelChanges {
      PanelChanges(
        clock: time.clock,
        listed: {
          try self.state.withLock { state in
            if state.isSilent { throw EngineError.closed }
            return state.listed.mapValues(\.size)
          }
        },
        send: {
          // As `EngineControl.perform` does.
          try Task.checkCancellation()
          self.send($0)
        },
        enter: {
          self.state.withLock { state in
            if state.hasNoLock { return .unavailable }
            if state.turnIsTaken {
              if state.churns { state.turns += 1 }
              return .taken(holder: "\(state.turns)")
            }
            state.turnIsTaken = true
            state.turns += 1
            return .turn(Turn(self))
          }
        }, onMove: { self.state.withLock { $0.heardMoves += 1 } })
    }

    func send(_ command: EngineCommand) {
      state.withLock { state in
        state.sent.append(command)
        switch command {
        case .display(let port, let width, let height, _):
          state.engine[port] = Size(width: width, height: height)
        case .displayOff(let port): state.engine[port] = nil
        default: break
        }
      }
      self.command.yield()
    }
    /// Does this for all panels at the same time.
    func forAll(_ change: @escaping @Sendable (Int) async throws -> Void) async throws {
      time.expect(15)
      defer { time.expect(1) }
      try await withThrowingTaskGroup(of: Void.self) { group in
        for port in 1...15 {
          group.addTask {
            defer { self.time.taskEnded() }
            try await change(port)
          }
        }
        try await group.waitForAll()
      }
    }
    func settle() { state.withLock { for _ in 0..<1000 { $0.step() } } }
    var pictures: [Int] { state.withLock { state in (1...15).filter(state.showsPicture) } }
    var listed: [Int] { state.withLock { $0.listed.keys.sorted() } }
  }

  private let size = Size(width: 1080, height: 1920)

  /// The fault, as the lab saw it. Everything at once, and Android misses some.
  @Test func fifteenAtOnceLoseEvents() {
    let android = Android()
    for port in 1...15 { android.send(.display(port, width: 1080, height: 1920)) }
    android.settle()
    #expect(android.listed.count == 7)
    #expect(android.state.withLock { $0.dropped } == 8)
    // Switching all off leaks some of those that it had.
    android.state.withLock { state in
      for port in 1...15 { state.listed[port] = (size, state.tokens[port] ?? 0) }
    }
    for port in 1...15 { android.send(.displayOff(port)) }
    android.settle()
    #expect(android.listed.count == 8)
  }

  /// Half a second for each display, and a full one on a busy Mac. The last in the
  /// queue then waits for longer than anybody may keep the turn.
  @Test(arguments: [10, 20])
  func fifteenInTurnLoseNothing(slowness: Int) async throws {
    let android = Android()
    android.state.withLock { $0.slowness = slowness }
    let changes = android.changes()
    try await android.forAll { port in _ = try await changes.plug(port, size, rate: 60) }
    android.settle()
    #expect(android.pictures == Array(1...15))
    try await android.forAll { port in try await changes.unplug(port) }
    android.settle()
    #expect(android.listed.isEmpty)
    #expect(android.state.withLock { $0.dropped } == 0)
  }

  @Test func aMissingPanelComesBackAtTheRightSize() async throws {
    let android = Android()
    android.state.withLock { $0.isDeaf = true }
    let changes = android.changes()
    #expect(try await !changes.plug(8, size, rate: 60))
    #expect(try await changes.repair(8, size, rate: 60, attempt: 0) == .notListed)
    android.state.withLock { $0.isDeaf = false }
    #expect(try await changes.repair(8, size, rate: 60, attempt: 1) == .listed)
    #expect(android.pictures == [8])
    #expect(android.state.withLock { $0.listed[8]?.size } == size)
  }

  /// Android misses all the tries of a window, and hears of its panel only later.
  @Test func aPanelThatComesLateHasTheRightSize() async throws {
    let android = Android()
    android.state.withLock { $0.isDeaf = true }
    let changes = android.changes()
    #expect(try await !changes.plug(8, size, rate: 60))
    var repairs = PanelRepairs()
    while let attempt = repairs.next(for: .missing) {
      let outcome = try await changes.repair(8, size, rate: 60, attempt: attempt)
      #expect(outcome == .notListed)
      repairs.record(outcome, of: .missing)
    }
    #expect(repairs.isMissingForLong)
    #expect(android.state.withLock { $0.engine[8] } == size)
  }

  /// Android doesn't say what it has, for longer than a window has tries.
  @Test func aTryWithoutAnAnswerIsNotLost() async throws {
    let android = Android()
    android.state.withLock { $0.isDeaf = true }
    let changes = android.changes()
    #expect(try await !changes.plug(8, size, rate: 60))
    android.state.withLock {
      $0.isDeaf = false
      $0.isSilent = true
    }
    var repairs = PanelRepairs()
    for _ in 0...PanelRepairs.limit {
      let attempt = try #require(repairs.next(for: .missing))
      let outcome = try await changes.repair(8, size, rate: 60, attempt: attempt)
      #expect(outcome == .unanswered)
      repairs.record(outcome, of: .missing)
    }
    // The person hears of it all the same.
    #expect(repairs.isMissingForLong)
    android.state.withLock { $0.isSilent = false }
    let attempt = try #require(repairs.next(for: .missing))
    #expect(try await changes.repair(8, size, rate: 60, attempt: attempt) == .listed)
    #expect(android.pictures == [8])
  }

  /// A window can open with a size that is a little off, so this must come to an end.
  @Test func aWrongSizeIsNotTriedForEver() {
    var repairs = PanelRepairs()
    for _ in 0..<PanelRepairs.limit { repairs.record(.unanswered, of: .wrongSize) }
    #expect(repairs.next(for: .wrongSize) == nil)
    // The other fault has tries of its own.
    #expect(repairs.next(for: .missing) == 0)
    #expect(!repairs.isMissingForLong)
  }

  /// A panel that is off in the engine and still there in Android.
  private func leaked(_ size: Size) -> Android {
    let android = Android()
    android.send(.display(8, width: size.width, height: size.height))
    android.settle()
    android.state.withLock { $0.isDeaf = true }
    android.send(.displayOff(8))
    android.settle()
    android.state.withLock {
      $0.isDeaf = false
      $0.sent = []
    }
    #expect(android.listed == [8] && android.pictures.isEmpty)
    return android
  }

  @Test(arguments: [(1080, 1920), (640, 480)])
  func aLeakedPanelGoes(width: Int, height: Int) async {
    let android = leaked(Size(width: width, height: height))
    // What the lab tried by hand. The composer has nothing new to say.
    android.send(.displayOff(8))
    android.settle()
    #expect(android.listed == [8])
    // And an "on" alone brings a display without a picture.
    android.send(.display(8, width: 700, height: 700))
    android.settle()
    #expect(android.listed == [8] && android.pictures.isEmpty)
    android.state.withLock { $0.isDeaf = true }
    android.send(.displayOff(8))
    android.settle()
    android.state.withLock { $0.isDeaf = false }

    await android.changes().reclaim(8)
    #expect(android.listed.isEmpty)
    #expect(android.state.withLock { $0.engine.isEmpty })
  }

  @Test func aPanelIsNeverLeftOn() async {
    // Android hears nothing at all.
    let deaf = leaked(size)
    deaf.state.withLock { $0.isDeaf = true }
    await deaf.changes().reclaim(8)
    #expect(deaf.state.withLock { $0.engine.isEmpty })
    #expect(deaf.state.withLock { $0.sent.last } == .displayOff(8))

    // Its task ends in the middle.
    let ended = leaked(size)
    ended.time.stand()
    let changes = ended.changes()
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await changes.reclaim(8) }
      // The test's end also ends this, because it cancels the stream.
      // The first ones in it are from before.
      for await _ in ended.commands where ended.state.withLock({ !$0.sent.isEmpty }) { break }
      group.cancelAll()
    }
    #expect(ended.state.withLock { $0.engine.isEmpty })
    // It had been on in between.
    #expect(ended.state.withLock { $0.sent.count } == 2)
  }

  /// A window closes before Android has listed its panel, and the next one takes it at
  /// once. The kernel shows both changes as none.
  @Test func aPanelThatIsReusedTooSoonStillHasAPicture() async throws {
    let android = Android()
    let changes = android.changes()
    android.send(.display(8, width: 1080, height: 1920))
    android.state.withLock { $0.step() }
    try await changes.unplug(8)
    #expect(try await changes.plug(8, size, rate: 60))
    android.settle()
    #expect(android.pictures == [8])
  }

  @Test func windowsDoNotWaitForAnAndroidThatStops() async throws {
    let android = Android()
    #expect(try await android.changes().plug(3, size, rate: 60))
    android.state.withLock { $0.isSilent = true }
    let steps = android.time.steps
    try await android.changes().unplug(3)
    #expect(android.time.steps == steps)
    #expect(android.state.withLock { $0.engine.isEmpty })
  }

  /// Somebody has the turn and hangs.
  @Test func nobodyWaitsForEver() async throws {
    let android = Android()
    android.state.withLock { $0.turnIsTaken = true }
    #expect(try await android.changes().plug(3, size, rate: 60))
    // One more step for Android to show it.
    #expect(android.time.time == PanelChanges.turn + PanelChanges.interval)
  }

  /// Somebody rewrites the lock all the time. That looks like a queue that moves.
  @Test func aQueueWithoutEndIsLeft() async throws {
    let android = Android()
    android.state.withLock {
      $0.turnIsTaken = true
      $0.churns = true
    }
    #expect(try await android.changes().plug(3, size, rate: 60))
    #expect(android.time.time == PanelChanges.queue + PanelChanges.interval)
    // Whoever waits for this one can see that the queue moves.
    #expect(android.state.withLock { $0.heardMoves } > 1000)
  }

  @Test func withoutALockNobodyWaits() async throws {
    let android = Android()
    android.state.withLock { $0.hasNoLock = true }
    #expect(try await android.changes().plug(3, size, rate: 60))
    #expect(android.time.steps == 1)
  }

  /// Android is slow, and the panel comes while the repair waits for its turn.
  @Test func aHealthyPanelIsLeftAlone() async throws {
    let android = Android()
    android.send(.display(8, width: 1080, height: 1920))
    android.settle()
    #expect(try await android.changes().repair(8, size, rate: 60, attempt: 0) == .listed)
    #expect(android.state.withLock { $0.sent.count } == 1)
  }

  /// The way back to the right size got lost, in Android or before the engine.
  @Test(arguments: [true, false])
  func aHalfRepairedPanelGetsItsSize(engineHasIt: Bool) async throws {
    let android = Android()
    let other = Size(width: size.width, height: size.height + 2)
    #expect(PanelChanges.isHalfRepaired(other, wanted: size))
    #expect(!PanelChanges.isHalfRepaired(size, wanted: size))
    android.send(.display(8, width: other.width, height: other.height))
    android.settle()
    if engineHasIt {
      android.state.withLock { $0.isDeaf = true }
      android.send(.display(8, width: size.width, height: size.height))
      android.settle()
      android.state.withLock { $0.isDeaf = false }
    }
    #expect(android.state.withLock { $0.listed[8]?.size } == other)
    let first = try await android.changes().repair(8, size, rate: 60, attempt: 0)
    // The same size again is no news, if the engine has it already.
    #expect(first == (engineHasIt ? .notListed : .listed))
    if engineHasIt {
      #expect(try await android.changes().repair(8, size, rate: 60, attempt: 1) == .listed)
    }
    #expect(android.state.withLock { $0.listed[8]?.size } == size)
    #expect(android.pictures == [8])
  }

  @Test func withoutAnAnswerNothingIsChanged() async throws {
    let android = Android()
    android.state.withLock { $0.isSilent = true }
    #expect(try await android.changes().repair(8, size, rate: 60, attempt: 0) == .unanswered)
    #expect(android.state.withLock { $0.sent.isEmpty })
    // Nor does it keep the turn from anybody.
    #expect(android.state.withLock { $0.turns } == 0)
  }

  /// The next window must not wait for an event that Android dropped.
  @Test func aLostEventCostsTheOthersOneSecond() async throws {
    let android = Android()
    android.state.withLock { $0.isDeaf = true }
    #expect(try await !android.changes().plug(3, size, rate: 60))
    #expect(android.time.time == PanelChanges.settles)
    #expect(!android.state.withLock { $0.turnIsTaken })
  }

  @Test func oneWindowWaitsOnlyForAndroid() async throws {
    let android = Android()
    #expect(try await android.changes().plug(3, size, rate: 60))
    #expect(android.time.steps == 1)
  }
}
