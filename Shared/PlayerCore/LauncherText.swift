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
        "Its Android instance was removed or set aside. You can move this launcher to the Trash. If you restore the instance, Emulatte makes the launcher again when Android starts.",
      proceed: "Move to Trash")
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
