import Testing

@testable import PlayerCore

/// The kind of build is given here. That the app reads its own signature, asks
/// before it runs a flag and exits with the status needs a Mac.
@Suite("Developer flags")
struct DeveloperFlagTests {
  @Test(arguments: ["--inspect", "--probe"])
  func aDevelopmentBuildRunsTheFlag(argument: String) throws {
    let flag = try #require(DeveloperFlag(rawValue: argument))
    #expect(flag.refusal(isDevelopmentBuild: true) == nil)
  }

  @Test(arguments: ["--inspect", "--probe"])
  func aReleaseBuildRefusesTheFlag(argument: String) throws {
    let flag = try #require(DeveloperFlag(rawValue: argument))
    #expect(
      flag.refusal(isDevelopmentBuild: false) == "\(argument) needs a development build of Emulatte.")
    // Neither success nor the failure of a flag that ran.
    #expect(DeveloperFlag.refusedStatus != 0)
    #expect(DeveloperFlag.refusedStatus != 1)
  }

  @Test func diagnosticsIsNotOne() {
    #expect(DeveloperFlag(rawValue: "--diagnostics") == nil)
  }
}

@Suite("Command line diagnostics")
struct CommandLineDiagnosticsTests {
  @Test func aDevelopmentBuildAsksTheRunningSession() {
    #expect(CommandLineDiagnostics.filesOnlyNotice(isDevelopmentBuild: true) == nil)
  }

  @Test func aReleaseBuildSaysItReadsOnlyFiles() throws {
    let notice = try #require(
      CommandLineDiagnostics.filesOnlyNotice(isDevelopmentBuild: false))
    #expect(notice.hasPrefix("This build collects only files on this Mac."))
    #expect(!notice.contains("\n"))
  }
}
