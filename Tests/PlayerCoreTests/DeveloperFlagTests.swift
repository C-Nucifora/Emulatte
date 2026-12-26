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
