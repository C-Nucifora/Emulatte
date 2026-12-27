import Synchronization
import Testing

@testable import EngineClient

/// The way of a display from the engine to Android's list, with the socket in it that
/// loses events when many displays change at once.
@Suite("Changing panels without losing any", .timeLimit(.minutes(1)))
struct PanelChangesTests {
  private typealias Size = PanelChanges.Size

  /// Modelled on the image's composer patch, SurfaceFlinger's `EventThread` and the
  /// system server's `LocalDisplayAdapter`. Each step, the composer looks at the
  /// engine once and the system server handles one event.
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
      /// No time passes until the task is cancelled.
      var stands = false
      /// The guest service doesn't answer.
      var isSilent = false
      var turnIsTaken = false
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
    let state = Mutex(State())

    final class Turn: Sendable {
      let android: Android
      init(_ android: Android) { self.android = android }
      deinit { android.state.withLock { $0.turnIsTaken = false } }
    }

    func changes() -> PanelChanges {
      PanelChanges(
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
          let isFree = self.state.withLock { state in
            defer { state.turnIsTaken = true }
            return !state.turnIsTaken
          }
          return isFree ? Turn(self) : nil
        },
        pause: { _ in
          while self.state.withLock({ $0.stands }), !Task.isCancelled { await Task.yield() }
          try Task.checkCancellation()
          self.state.withLock { $0.step() }
          await Task.yield()
        }, now: { self.state.withLock { PanelChanges.interval * $0.steps } })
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

  @Test func fifteenInTurnLoseNothing() async throws {
    let android = Android()
    // Half a second for each display. Without turns, all fifteen come during the first.
    android.state.withLock { $0.slowness = 10 }
    let changes = android.changes()
    try await withThrowingTaskGroup(of: Void.self) { group in
      for port in 1...15 {
        group.addTask { _ = try await changes.plug(port, size, rate: 60) }
      }
      try await group.waitForAll()
    }
    android.settle()
    #expect(android.pictures == Array(1...15))
    try await withThrowingTaskGroup(of: Void.self) { group in
      for port in 1...15 { group.addTask { try await changes.unplug(port) } }
      try await group.waitForAll()
    }
    android.settle()
    #expect(android.listed.isEmpty)
    #expect(android.state.withLock { $0.dropped } == 0)
  }

  @Test func aMissingPanelComesBackAtTheRightSize() async throws {
    let android = Android()
    android.state.withLock { $0.isDeaf = true }
    let changes = android.changes()
    #expect(try await !changes.plug(8, size, rate: 60))
    #expect(try await !changes.repair(8, size, rate: 60, attempt: 0))
    // The size of the last try is no news to the composer, so the next one differs.
    android.state.withLock { $0.isDeaf = false }
    #expect(try await changes.repair(8, size, rate: 60, attempt: 1))
    #expect(android.pictures == [8])
    #expect(android.state.withLock { $0.listed[8]?.size } == size)

    android.state.withLock { $0.isDeaf = true }
    #expect(try await !changes.plug(9, size, rate: 60))
    android.state.withLock { $0.isDeaf = false }
    #expect(try await changes.repair(9, size, rate: 60, attempt: 0))
    #expect(android.pictures == [8, 9])
    #expect(android.state.withLock { $0.listed[9]?.size } == size)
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
    ended.state.withLock { $0.stands = true }
    let changes = ended.changes()
    await withTaskGroup(of: Void.self) { group in
      group.addTask { await changes.reclaim(8) }
      while !Task.isCancelled, ended.state.withLock({ $0.sent.isEmpty }) { await Task.yield() }
      group.cancelAll()
    }
    #expect(ended.state.withLock { $0.engine.isEmpty })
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
    android.state.withLock {
      $0.isSilent = true
      $0.steps = 0
    }
    try await android.changes().unplug(3)
    #expect(android.state.withLock { $0.steps } == 0)
    #expect(android.state.withLock { $0.engine.isEmpty })
  }

  /// Somebody has the turn and hangs.
  @Test func nobodyWaitsForEver() async throws {
    let android = Android()
    android.state.withLock { $0.turnIsTaken = true }
    #expect(try await android.changes().plug(3, size, rate: 60))
    let waited = android.state.withLock { PanelChanges.interval * $0.steps }
    #expect(waited >= PanelChanges.turn && waited <= PanelChanges.turn + PanelChanges.settles)
  }

  /// The next window must not wait for an event that Android dropped.
  @Test func aLostEventCostsTheOthersOneSecond() async throws {
    let android = Android()
    android.state.withLock { $0.isDeaf = true }
    #expect(try await !android.changes().plug(3, size, rate: 60))
    #expect(android.state.withLock { PanelChanges.interval * $0.steps } == PanelChanges.settles)
    #expect(!android.state.withLock { $0.turnIsTaken })
  }

  @Test func oneWindowWaitsOnlyForAndroid() async throws {
    let android = Android()
    #expect(try await android.changes().plug(3, size, rate: 60))
    #expect(android.state.withLock { $0.steps } == 1)
  }
}
