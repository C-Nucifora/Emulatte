import AppLaunchers
import Foundation
import Testing

@Suite("Launcher checks")
struct LauncherChecksTests {
  private var checks = LauncherChecks<String, String>()

  @Test mutating func requestsWaitForOneCheck() {
    #expect(checks.receive("wake", from: "notes", pid: 7) == .check)
    #expect(checks.receive("wake", from: "notes", pid: 7) == .ignore)
    #expect(checks.receive("system", from: "notes", pid: 7) == .ignore)
    #expect(checks.finish("notes", pid: 7, accepted: true) == ["wake", "system"])
    #expect(checks.receive("wake", from: "notes", pid: 7) == .handle)
    #expect(checks.finish("notes", pid: 7, accepted: true) == nil)
  }

  @Test mutating func aRefusedProcessIsNotCheckedAgain() {
    _ = checks.receive("wake", from: "notes", pid: 7)
    #expect(checks.finish("notes", pid: 7, accepted: false) == ["wake"])
    #expect(checks.refused("notes", pid: 7))
    #expect(checks.receive("wake", from: "notes", pid: 7) == .ignore)
  }

  @Test mutating func aProcessThatEndsDuringItsCheckGetsNoAnswer() {
    _ = checks.receive("wake", from: "notes", pid: 7)
    checks.forget("notes", pid: 7)
    #expect(checks.finish("notes", pid: 7, accepted: true) == nil)
  }

  @Test func aRepairCanOnlyRetryTheOriginalSession() throws {
    let session = UUID()
    let library = try #require(LauncherRetry(session: session, isRunning: true))
    #expect(library.arguments(current: session) == ["--session", session.uuidString])
    #expect(library.arguments(current: nil) == nil)
    #expect(library.arguments(current: UUID()) == nil)
    let dock = try #require(LauncherRetry(session: nil, isRunning: true))
    #expect(dock.arguments(current: nil) == [])
    #expect(dock.arguments(current: session) == [])
    #expect(LauncherRetry(session: session, isRunning: false) == nil)
    #expect(LauncherRetry(session: nil, isRunning: false) == nil)
  }

  @Test mutating func aReusedProcessNumberStartsOver() {
    _ = checks.receive("wake", from: "notes", pid: 7)
    _ = checks.finish("notes", pid: 7, accepted: true)
    #expect(checks.receive("wake", from: "maps", pid: 7) == .check)
    // The old process's end is reported late, and must not touch the new one.
    checks.forget("notes", pid: 7)
    #expect(checks.finish("maps", pid: 7, accepted: true) == ["wake"])
  }
}
