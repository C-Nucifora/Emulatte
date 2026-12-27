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
    #expect(CommandLineDiagnostics.managerAnswers(isDevelopmentBuild: true))
  }

  @Test func aReleaseBuildSaysItReadsOnlyFiles() throws {
    let notice = try #require(
      CommandLineDiagnostics.filesOnlyNotice(isDevelopmentBuild: false))
    #expect(notice.hasPrefix("This build collects only files on this Mac."))
    #expect(!notice.contains("\n"))
    // Whoever started the command must not get it from the app that runs either.
    #expect(!CommandLineDiagnostics.managerAnswers(isDevelopmentBuild: false))
  }
}

/// Each case gives what the process would report. That the app reads its
/// signature and bundle right, in a real launcher or copy, needs a Mac.
@Suite("Who may run a command line flag")
struct CommandLineCallerTests {
  private static let flags = ["--inspect", "--probe", "--diagnostics"]
  private static let app = "org.local.emulatte"
  private static let launcher = "org.local.emulatte.launcher.h0123456789abcdef0123456789abcdef"

  struct Kind: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let signing: String?
    let bundle: String?
    let type: String
    let isLauncher: Bool
  }

  private static let others = [
    Kind(testDescription: "launcher", signing: launcher, bundle: launcher, type: "app", isLauncher: true),
    Kind(testDescription: "launcher told it is in the app", signing: launcher, bundle: app, type: "app", isLauncher: false),
    Kind(testDescription: "bare copy", signing: app, bundle: nil, type: "", isLauncher: false),
    Kind(testDescription: "swift build", signing: "Emulatte", bundle: nil, type: "", isLauncher: false),
    Kind(testDescription: "another bundle", signing: app, bundle: "org.example.other", type: "app", isLauncher: false),
    Kind(testDescription: "not an app bundle", signing: app, bundle: app, type: "bundle", isLauncher: false),
    Kind(testDescription: "signed as something else", signing: "org.example.other", bundle: app, type: "app", isLauncher: false),
    Kind(testDescription: "names an Android app", signing: app, bundle: app, type: "app", isLauncher: true),
    Kind(testDescription: "unreadable signature", signing: nil, bundle: app, type: "app", isLauncher: false),
  ]

  private func caller(_ kind: Kind, development: Bool) -> CommandLineCaller {
    CommandLineCaller(
      signingIdentifier: kind.signing, bundleIdentifier: kind.bundle, bundleExtension: kind.type,
      isLauncher: kind.isLauncher, isDevelopmentBuild: development)
  }

  @Test(arguments: others)
  func nothingButTheAppRunsAFlag(kind: Kind) {
    for flag in Self.flags {
      for development in [false, true] {
        #expect(
          caller(kind, development: development).refusal(of: flag)
            == "\(flag) runs only in the Emulatte app.")
      }
    }
  }

  @Test func theAppRunsWhatItsBuildAllows() {
    let app = Kind(
      testDescription: "app", signing: Self.app, bundle: Self.app, type: "app", isLauncher: false)
    for flag in Self.flags {
      #expect(caller(app, development: true).refusal(of: flag) == nil)
    }
    let release = caller(app, development: false)
    #expect(release.refusal(of: "--inspect") == "--inspect needs a development build of Emulatte.")
    #expect(release.refusal(of: "--probe") == "--probe needs a development build of Emulatte.")
    // It runs there and reads only files.
    #expect(release.refusal(of: "--diagnostics") == nil)
  }
}
