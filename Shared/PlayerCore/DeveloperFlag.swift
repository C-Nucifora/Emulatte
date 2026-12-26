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
}
