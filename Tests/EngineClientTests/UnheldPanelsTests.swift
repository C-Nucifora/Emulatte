import Foundation
import Synchronization
import Testing

@testable import EngineClient

/// The engine can switch a panel off without Android noticing. The closed window has
/// gone by then, so the manager has to look.
@Suite("Panels that no window has", .timeLimit(.minutes(1)))
struct UnheldPanelsTests {
  /// The locks and Android's list. Time passes only in `pause`, without a clock.
  private final class Mac: Sendable {
    struct State {
      var listed: Set<Int> = []
      var held: Set<Int> = []
      /// Locks that carry a launcher's name. The manager writes none.
      var named: Set<Int> = []
      /// Runs while the manager holds a lock.
      var duringHold: (@Sendable () async -> Void)?
      /// How many commands Android misses for a panel.
      var deaf: [Int: Int] = [:]
      /// Panels that leave the list by themselves after so many pauses.
      var leaving: [Int: Int] = [:]
      var off: [Int] = []
      var lost: [Set<Int>] = []
      var pauses = 0
      var unplugsHeld = false
    }
    let state = Mutex(State())
    private let looks = AsyncStream.makeStream(of: Void.self)

    /// Holds a lock until it goes.
    final class Lock: Sendable {
      let end: @Sendable () -> Void
      init(_ end: @escaping @Sendable () -> Void) { self.end = end }
      deinit { end() }
    }

    func panels() -> UnheldPanels {
      UnheldPanels(
        listed: { self.state.withLock { $0.listed } },
        claim: { port in
          guard self.state.withLock({ $0.held.insert(port).inserted }) else { return nil }
          return Lock { self.state.withLock { _ = $0.held.remove(port) } }
        },
        reclaim: { port in
          await self.state.withLock { $0.duringHold }?()
          self.state.withLock { state in
            // Never without the lock, or a new window could lose its panel.
            if !state.held.contains(port) { state.unplugsHeld = true }
            state.off.append(port)
            if let left = state.deaf[port], left > 0 {
              state.deaf[port] = left - 1
            } else {
              state.listed.remove(port)
            }
          }
        },
        pause: { _ in
          try Task.checkCancellation()
          self.state.withLock { state in
            state.pauses += 1
            for (port, left) in state.leaving {
              state.leaving[port] = left - 1
              if left <= 1 { state.listed.remove(port) }
            }
          }
          await Task.yield()
        }, onLost: { lost in self.state.withLock { $0.lost.append(lost) } })
    }

    func until(_ condition: (borrowing State) -> Bool) async throws {
      while !state.withLock({ condition($0) }) { try await Task.sleep(for: .milliseconds(1)) }
    }
  }

  /// The lab's order: fifteen windows close, and Android misses one of them.
  @Test func aPanelThatAndroidMissedIsSwitchedOffAgain() async throws {
    let mac = Mac()
    mac.state.withLock {
      $0.listed = [0, 8]
      $0.deaf = [8: 1]
    }
    let panels = mac.panels()
    await panels.look()
    try await mac.until { $0.listed == [0] }
    #expect(mac.state.withLock { $0.off } == [8, 8])
    #expect(mac.state.withLock { $0.lost }.isEmpty)
    #expect(!mac.state.withLock { $0.unplugsHeld })
  }

  @Test func windowsKeepTheirPanels() async throws {
    let mac = Mac()
    mac.state.withLock {
      $0.listed = Set(0...15)
      $0.held = Set(1...15).subtracting([8])
    }
    await mac.panels().look()
    try await mac.until { !$0.listed.contains(8) }
    #expect(mac.state.withLock { $0.off } == [8])
    #expect(mac.state.withLock { $0.listed } == Set(0...15).subtracting([8]))
  }

  /// Android takes a moment after every close, and that is nothing to act on.
  @Test func aPanelThatIsJustGoingNeedsNothing() async throws {
    let mac = Mac()
    mac.state.withLock {
      $0.listed = Set(0...15)
      $0.leaving = Dictionary(uniqueKeysWithValues: (1...15).map { ($0, 1) })
    }
    await mac.panels().look()
    try await mac.until { $0.listed == [0] }
    #expect(mac.state.withLock { $0.off }.isEmpty)
    #expect(mac.state.withLock { $0.lost }.isEmpty)
  }

  @Test func aLostPanelIsReportedAndLeftAlone() async throws {
    let mac = Mac()
    mac.state.withLock {
      $0.listed = [0, 8]
      $0.deaf = [8: 1000]
    }
    let panels = mac.panels()
    await panels.look()
    try await mac.until { $0.lost == [[8]] }
    #expect(mac.state.withLock { $0.pauses } == UnheldPanels.looks - 1)
    #expect(mac.state.withLock { $0.off } == [8, 8])
    // Later looks do nothing about it, but see when it goes by itself.
    mac.state.withLock { $0.leaving = [8: 1] }
    await panels.look()
    try await mac.until { $0.lost == [[8], []] }
    #expect(mac.state.withLock { $0.off } == [8, 8])
  }

  @Test func nothingHappensAfterTheEnd() async throws {
    let mac = Mac()
    mac.state.withLock { $0.listed = [0, 8] }
    let panels = mac.panels()
    await panels.stop()
    await panels.look()
    for _ in 0..<100 { await Task.yield() }
    #expect(mac.state.withLock { $0.off.isEmpty && $0.pauses == 0 })
  }

  /// A fifteenth window looks for a panel at the very moment when the manager holds
  /// the lock of the one that Android kept.
  @Test func aNewWindowWaitsThroughTheManagersHold() async throws {
    let mac = Mac()
    let windows = Set(1...15).subtracting([8])
    let taken = Mutex<[Int?]>([])
    mac.state.withLock { state in
      state.listed = Set(0...15)
      state.held = windows
      state.named = windows
      state.duringHold = {
        // The first look is inside the hold. The rest come after it.
        let pauses = Mutex(0)
        let first = AsyncStream.makeStream(of: Void.self)
        Task {
          let port = try? await PanelTurnover.take(
            patience: .seconds(1000),
            pause: { _ in
              if pauses.withLock({ $0 += 1; return $0 }) == 1 { first.continuation.finish() }
              try await Task.sleep(for: .milliseconds(1))
            }, ports: { mac.state.withLock { $0.listed } },
            lease: { ports in
              mac.state.withLock { state in
                let free = (1...15).first { !ports.contains($0) && !state.held.contains($0) }
                if let free { state.held.insert(free) }
                return free
              }
            }, hasWindow: { port in mac.state.withLock { $0.named.contains(port) } })
          taken.withLock { $0.append(port) }
          first.continuation.finish()
        }
        for await _ in first.stream {}
      }
    }
    await mac.panels().look()
    while taken.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
    #expect(taken.withLock { $0 } == [8])
  }

  @Test func fifteenWindowsAreRefusedAtOnce() async throws {
    let port = try await PanelTurnover.take(
      patience: .seconds(1000), pause: { _ in throw CancellationError() }, ports: { Set(0...15) },
      lease: { _ -> Int? in nil }, hasWindow: { _ in true })
    #expect(port == nil)
  }

  @Test func theWaitForAPanelEnds() async throws {
    let port = try await PanelTurnover.take(
      patience: .zero, pause: { _ in throw CancellationError() }, ports: { Set(0...15) },
      lease: { _ -> Int? in nil }, hasWindow: { $0 != 8 })
    #expect(port == nil)
  }

  @Test func aLockNamesItsLauncher() {
    let owner = PanelOwner(session: "A1", process: 7)
    #expect(PanelOwner(owner.text) == owner)
    for text in ["", "A1", "A1:", ":7", "A1:0", "A1:-7", "A1:7:8", "A1:seven"] {
      #expect(PanelOwner(text) == nil)
    }
  }

  @Test func theLibrarySaysHowManyWindowsAreLeft() {
    #expect(UnheldPanels.warning(for: []) == nil)
    #expect(UnheldPanels.warning(for: [8])?.hasSuffix("you can open at most 14 app windows.") == true)
    #expect(UnheldPanels.warning(for: Set(2...15))?.hasSuffix("at most 1 app window.") == true)
    #expect(UnheldPanels.warning(for: Set(1...15))?.hasSuffix("no app windows.") == true)
  }
}
