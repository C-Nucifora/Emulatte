/// What an app launcher says when it can't open its Android instance yet.
public enum LauncherText {
  public struct Question: Equatable, Sendable {
    public let title: String
    public let detail: String
    public let proceed: String
  }

  /// `running` and `own` are instance names. Only one instance runs at a time.
  public static func replace(app: String, own: String, running: String) -> Question {
    Question(
      title: "Stop \(quoted(running)) and open \(isolated(app))?",
      detail:
        "\(isolated(app)) belongs to \(quoted(own)). Emulatte runs one Android instance at a time. Stopping \(quoted(running)) closes its apps, and you may lose unsaved changes.",
      proceed: "Stop and Open")
  }

  public static func gone(app: String) -> Question {
    Question(
      title: "Cannot open \(isolated(app))",
      detail:
        "Its Android instance was removed or set aside. You can move this launcher to the Trash. If you restore the instance, you can open the app from the Emulatte library to make a new launcher.",
      proceed: "Move to Trash")
  }

  public static func misplaced(app: String) -> String {
    "This launcher was copied or moved. It only works where Emulatte made it, in Applications > Emulatte in your home folder. Open \(isolated(app)) from the Emulatte library. You can delete this copy."
  }

  /// After the instance itself has moved.
  public static let leftover =
    "The Android instance is in the Trash. Emulatte couldn’t move all its app launchers or window positions to the Trash. Any launchers that are left are in Applications > Emulatte in your home folder. Emulatte tries again when you open or quit it."

  /// Emulatte runs but one of its answers is overdue.
  public static let noAnswer =
    "Emulatte didn’t answer in time. Try again. If that doesn’t help, quit this app and open it again."

  public static let waiting =
    "Waiting for Emulatte…\nOpen Android System if you need to unlock."

  /// The manager also stays silent while it asks something itself.
  public static let silent =
    "Emulatte isn’t answering. Check whether it’s showing a question. You can keep waiting or cancel."

  public static func switching(app: String, to target: String) -> String {
    "Emulatte is switching to \(quoted(target)). Wait until it has started, then open \(isolated(app)) again."
  }

  /// `running` is nil if nothing ran.
  public static func cannotReplace(own: String, running: String?, problem: String) -> String {
    let now = running.map { "\(quoted($0)) is still running." } ?? "No Android instance is running."
    return "Emulatte can’t start \(quoted(own)). \(problem) \(now)"
  }

  public static func stoppedForNothing(own: String, stopped: String, problem: String) -> String {
    "Emulatte stopped \(quoted(stopped)), but couldn’t start \(quoted(own)). \(problem) No Android instance is running."
  }

  public static func usesRunningEngine(app: String, own: String) -> String {
    "\(isolated(app)) belongs to \(quoted(own)), but Emulatte is set to use a running engine. Disconnect, choose Local engine in Android Runtime, then open \(isolated(app)) again."
  }

  public static func needsRunningEngine(app: String) -> String {
    "\(isolated(app)) belongs to an engine that Emulatte didn’t start. Stop Android, choose Running engine in Android Runtime and connect. Then open \(isolated(app)) again."
  }

  /// A name can run right to left without reordering the sentence around it.
  private static func isolated(_ name: String) -> String { "\u{2068}\(name)\u{2069}" }
  private static func quoted(_ name: String) -> String { "“\(isolated(name))”" }
}
