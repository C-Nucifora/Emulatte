/// Command-line flags that only a development build runs. Any program of this Mac
/// user can start the app with arguments. `--inspect` would read files with
/// Emulatte's permissions, and `--probe` does not check which engine answers.
public enum DeveloperFlag: String, CaseIterable, Sendable {
  case inspect = "--inspect"
  case probe = "--probe"

  /// `EX_UNAVAILABLE`. A flag that runs and fails exits with 1.
  public static let refusedStatus: Int32 = 69

  /// The line for standard error, or nil if this build runs the flag.
  public func refusal(isDevelopmentBuild: Bool) -> String? {
    isDevelopmentBuild ? nil : "\(rawValue) needs a development build of Emulatte."
  }
}

/// `--diagnostics` runs in every build, started by any program of this Mac user.
/// Outside development it must not lend that program Emulatte's way into the
/// engine and Android.
public enum CommandLineDiagnostics {
  /// The line for standard error, or nil if this build also asks the running
  /// engine and Android.
  public static func filesOnlyNotice(isDevelopmentBuild: Bool) -> String? {
    isDevelopmentBuild
      ? nil
      : "This build collects only files on this Mac. For engine and Android details, use Help > Collect Diagnostics… in Emulatte."
  }

  /// Whether the running app answers a request for a report. The command line sends
  /// none outside development, but this must not rest on the program that asks. A
  /// signature says whose code runs and not who started it.
  public static func managerAnswers(isDevelopmentBuild: Bool) -> Bool { isDevelopmentBuild }
}

/// The process that was started with `--inspect`, `--probe` or `--diagnostics`.
/// Every launcher holds a copy of the app's program, signed ad hoc, so the copy
/// looks like a development build also beside a release app. Only the app
/// itself runs these flags. Anything else is refused them, because it could
/// lend whoever starts it what macOS or Emulatte grants to that copy.
public struct CommandLineCaller: Sendable {
  /// From the running code's signature. CoreFoundation takes the main bundle
  /// from the `CFProcessPath` environment variable, so the bundle's word alone
  /// is not enough.
  let signingIdentifier: String?
  let bundleIdentifier: String?
  let bundleExtension: String
  /// A launcher names its Android app with `PlayerPackage`.
  let isLauncher: Bool
  let isDevelopmentBuild: Bool

  public init(
    signingIdentifier: String?, bundleIdentifier: String?, bundleExtension: String,
    isLauncher: Bool, isDevelopmentBuild: Bool
  ) {
    self.signingIdentifier = signingIdentifier
    self.bundleIdentifier = bundleIdentifier
    self.bundleExtension = bundleExtension
    self.isLauncher = isLauncher
    self.isDevelopmentBuild = isDevelopmentBuild
  }

  /// The line for standard error, or nil if `argument` may run.
  public func refusal(of argument: String) -> String? {
    guard !isLauncher, bundleExtension == "app", bundleIdentifier == PlayerPaths.identifier,
      signingIdentifier == PlayerPaths.identifier
    else { return "\(argument) runs only in the Emulatte app." }
    return DeveloperFlag(rawValue: argument)?.refusal(isDevelopmentBuild: isDevelopmentBuild)
  }
}
