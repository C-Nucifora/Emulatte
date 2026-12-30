import AppLaunchers
import Foundation
import Lifecycle
import TestSupport
import Testing

@testable import Emulatte
@testable import PlayerCore

@Suite("A launcher that waits")
@MainActor
struct LauncherWaitTests {
  @Test func aCancelledSwitchHoldsTheSessionUntilItsCheckReturns() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: support) }
    let session = RuntimeManager()
    let (stream, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    // A system call can still be finishing after the check was cancelled.
    let worker = Task { for await _ in stream {} }
    let (started, signal) = AsyncStream<Void>.makeStream()
    session.checkSwitch(acquire: { try SessionLock(support: support) }) {
      signal.finish()
      await worker.value
      #expect(Task.isCancelled)
      #expect(throws: PlayerError.self) { try SessionLock(support: support) }
    }
    try await bounded { for await _ in started {} }
    session.dropSwitch()
    session.quitPending = true
    session.quitPending = false
    #expect(session.selectingInstance)
    #expect(!session.canChangeInstance)
    #expect(throws: PlayerError.self) { try SessionLock(support: support) }
    release.finish()
    try await bounded { @MainActor in
      while session.selectingInstance { await Task.yield() }
    }
    _ = try SessionLock(support: support)
  }

  @Test func cancellingBeforeASwitchCheckStartsSkipsTheLock() async throws {
    let session = RuntimeManager()
    session.checkSwitch(acquire: {
      Issue.record("The cancelled switch tried to acquire the session lock.")
      throw CancellationError()
    }) {
      Issue.record("The cancelled switch tried to select an instance.")
    }
    session.dropSwitch()
    try await bounded { @MainActor in
      while session.selectingInstance { await Task.yield() }
    }
  }

  @Test func anyAnswerTakesTheSilenceMessageBack() {
    for name in [
      RuntimeManager.wakeHeard, RuntimeManager.wakeReady, RuntimeManager.startFailed,
      RuntimeManager.otherAndroid, RuntimeManager.switchingAndroid,
    ] {
      let launcher = LauncherDelegate(
        app: GuestApp(package: "com.example.notes", activity: ".Main", label: "Notes"),
        owner: .instance(UUID()))
      #expect(launcher.waitingMessage == LauncherText.waiting)
      launcher.silence = ManagerSilence(at: .now - ManagerSilence.limit)
      #expect(launcher.waitingMessage == LauncherText.silent)
      launcher.receivedWake(Notification(name: name))
      #expect(launcher.waitingMessage == LauncherText.waiting)
    }
  }
}
