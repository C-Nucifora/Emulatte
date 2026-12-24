import AppLaunchers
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

  @Test mutating func aReusedProcessNumberStartsOver() {
    _ = checks.receive("wake", from: "notes", pid: 7)
    _ = checks.finish("notes", pid: 7, accepted: true)
    #expect(checks.receive("wake", from: "maps", pid: 7) == .check)
    // The old process's end is reported late, and must not touch the new one.
    checks.forget("notes", pid: 7)
    #expect(checks.finish("maps", pid: 7, accepted: true) == ["wake"])
  }
}
