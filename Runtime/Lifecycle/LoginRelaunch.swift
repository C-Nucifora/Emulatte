/// Whether macOS may reopen a launcher at the next login.
///
/// A launcher starts Android as soon as it opens, and macOS doesn't tell it
/// whether a person or the login window opened it. So it asks not to be reopened,
/// unless the user has Android running in the background anyway.
///
/// AppKit counts these calls, so each one has to be undone exactly once.
public struct LoginRelaunch {
  public enum Change: Equatable { case disable, enable }

  private var isDisabled = false

  public init() {}

  public mutating func update(keepReady: Bool) -> Change? {
    guard isDisabled == keepReady else { return nil }
    isDisabled.toggle()
    return isDisabled ? .disable : .enable
  }
}
