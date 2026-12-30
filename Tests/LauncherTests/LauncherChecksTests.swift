import AppLaunchers
import Foundation
import Testing

@Suite("Launcher checks")
struct LauncherChecksTests {
  private var checks = LauncherChecks<String, String>()
  private let notes = LauncherComponent(package: "org.notes", activity: ".Main")
  private let maps = LauncherComponent(package: "org.maps", activity: ".Main")

  @Test mutating func requestsWaitForOneCheck() {
    #expect(checks.receive("wake", from: "notes", pid: 7) == .check)
    #expect(checks.receive("wake", from: "notes", pid: 7) == .ignore)
    #expect(checks.receive("system", from: "notes", pid: 7) == .ignore)
    #expect(checks.finish("notes", pid: 7, accepted: notes) == ["wake", "system"])
    #expect(checks.receive("wake", from: "notes", pid: 7) == .handle)
    #expect(checks.finish("notes", pid: 7, accepted: notes) == nil)
  }

  @Test func aRunningLauncherKeepsItsAppWhenTheBundleMovesOrIsReplaced() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let path = root.appending(path: "Notes.app")
    try files.createDirectory(at: path, withIntermediateDirectories: true)
    let opened = try #require(OpenedBundle(path))
    var checks = LauncherChecks<OpenedBundle, String>()
    #expect(checks.receive("wake", from: opened, pid: 7) == .check)
    #expect(checks.finish(opened, pid: 7, accepted: notes) == ["wake"])

    try files.moveItem(at: path, to: root.appending(path: "Renamed.app"))
    #expect(checks.component(of: opened, pid: 7) == notes)
    try files.createDirectory(at: path, withIntermediateDirectories: false)
    let replacement = try #require(OpenedBundle(path))
    #expect(checks.component(of: replacement, pid: 7) == nil)
    #expect(checks.component(of: opened, pid: 7) == notes)
    checks.forget(opened, pid: 7)
    #expect(checks.component(of: opened, pid: 7) == nil)
  }

  @Test mutating func aRefusedProcessIsNotCheckedAgain() {
    _ = checks.receive("wake", from: "notes", pid: 7)
    #expect(checks.finish("notes", pid: 7, accepted: nil) == ["wake"])
    #expect(checks.refused("notes", pid: 7))
    #expect(checks.component(of: "notes", pid: 7) == nil)
    #expect(checks.receive("wake", from: "notes", pid: 7) == .ignore)
  }

  @Test mutating func aProcessThatEndsDuringItsCheckGetsNoAnswer() {
    _ = checks.receive("wake", from: "notes", pid: 7)
    checks.forget("notes", pid: 7)
    #expect(checks.finish("notes", pid: 7, accepted: notes) == nil)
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
    _ = checks.finish("notes", pid: 7, accepted: notes)
    #expect(checks.receive("wake", from: "maps", pid: 7) == .check)
    #expect(checks.component(of: "maps", pid: 7) == nil)
    #expect(checks.component(of: "notes", pid: 7) == nil)
    // The old process's end is reported late, and must not touch the new one.
    checks.forget("notes", pid: 7)
    #expect(checks.finish("maps", pid: 7, accepted: maps) == ["wake"])
    #expect(checks.component(of: "notes", pid: 7) == nil)
    #expect(checks.component(of: "maps", pid: 7) == maps)
  }
}
