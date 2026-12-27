import Foundation
import Synchronization
import TestSupport
import Testing

@testable import EngineClient

/// The engine can switch a panel off without Android noticing. The closed window has
/// gone by then, so the manager has to look.
@Suite("Panels that no window has", .timeLimit(.minutes(1)))
struct UnheldPanelsTests {
  /// The locks and Android's list.
  ///
  /// It leaves out how a panel is switched off, which `PanelChangesTests` has, and that
  /// real locks end with their process, which `DisplayLeaseTests` has. Only one thing
  /// happens at a time here, unless a test does more in `duringHold`.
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

    /// Holds a lock until it goes.
    final class Lock: Sendable {
      let end: @Sendable () -> Void
      init(_ end: @escaping @Sendable () -> Void) { self.end = end }
      deinit { end() }
    }

    func panels() -> UnheldPanels {
      UnheldPanels(
        clock: StepClock(step: UnheldPanels.interval) { self.step() }.clock,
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
        onLost: { lost in self.state.withLock { $0.lost.append(lost) } })
    }

    func step() {
      state.withLock { state in
        state.pauses += 1
        for (port, left) in state.leaving {
          state.leaving[port] = left - 1
          if left <= 1 { state.listed.remove(port) }
        }
      }
    }
    /// Looks, and returns once there is nothing left to do.
    func look(_ panels: UnheldPanels) async throws {
      try await bounded {
        await panels.look()
        await panels.finish()
      }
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
    try await mac.look(panels)
    #expect(mac.state.withLock { $0.listed } == [0])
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
    try await mac.look(mac.panels())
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
    try await mac.look(mac.panels())
    #expect(mac.state.withLock { $0.listed } == [0])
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
    try await mac.look(panels)
    #expect(mac.state.withLock { $0.lost } == [[8]])
    #expect(mac.state.withLock { $0.pauses } == UnheldPanels.looks - 1)
    #expect(mac.state.withLock { $0.off } == [8, 8])
    // Later looks do nothing about it, but see when it goes by itself.
    mac.state.withLock { $0.leaving = [8: 1] }
    try await mac.look(panels)
    #expect(mac.state.withLock { $0.lost } == [[8], []])
    #expect(mac.state.withLock { $0.off } == [8, 8])
  }

  @Test func nothingHappensAfterTheEnd() async throws {
    let mac = Mac()
    mac.state.withLock { $0.listed = [0, 8] }
    let panels = mac.panels()
    await panels.stop()
    try await mac.look(panels)
    #expect(mac.state.withLock { $0.off.isEmpty && $0.pauses == 0 })
  }

  /// A fifteenth window looks for a panel at the very moment when the manager holds
  /// the lock of the one that Android kept.
  @Test func aNewWindowWaitsThroughTheManagersHold() async throws {
    let mac = Mac()
    let windows = Set(1...15).subtracting([8])
    let taken = Mutex<Int?>(nil)
    mac.state.withLock { state in
      state.listed = Set(0...15)
      state.held = windows
      state.named = windows
      state.duringHold = {
        // Its first look is inside the hold. Then the hold ends, and Android lets go.
        let port = try? await PanelTurnover.take(
          clock: PanelClock(
            now: { .zero },
            pause: { _ in
              mac.state.withLock { state in
                state.held.remove(8)
                state.listed.remove(8)
              }
            }),
          ports: { mac.state.withLock { $0.listed } },
          lease: { ports in
            mac.state.withLock { state in
              let free = (1...15).first { !ports.contains($0) && !state.held.contains($0) }
              if let free { state.held.insert(free) }
              return free
            }
          }, hasWindow: { port in mac.state.withLock { $0.named.contains(port) } })
        taken.withLock { $0 = port }
        // Only once.
        mac.state.withLock { $0.duringHold = nil }
      }
    }
    try await mac.look(mac.panels())
    #expect(taken.withLock { $0 } == 8)
  }

  /// A pause would mean that somebody waits.
  private static let noTime = PanelClock(now: { .zero }, pause: { _ in throw CancellationError() })

  @Test func fifteenWindowsAreRefusedAtOnce() async throws {
    let port = try await PanelTurnover.take(
      clock: Self.noTime, ports: { Set(0...15) },
      lease: { _ -> Int? in nil }, hasWindow: { _ in true })
    #expect(port == nil)
  }

  @Test func theWaitForAPanelEnds() async throws {
    let time = StepClock(step: PanelTurnover.interval)
    let port = try await PanelTurnover.take(
      clock: time.clock, ports: { Set(0...15) }, lease: { _ -> Int? in nil },
      hasWindow: { $0 != 8 })
    #expect(port == nil)
    #expect(time.time >= PanelTurnover.patience)
    #expect(time.time < PanelTurnover.patience + PanelTurnover.interval)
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
