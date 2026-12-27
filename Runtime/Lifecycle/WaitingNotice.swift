/// A notice for the library's one error line that gives way to every failure.
///
/// A failure usually needs an answer, while this only says that something is worse
/// than it should be. So it waits until the line is empty. The person closes it like
/// any other error, and it doesn't come back unless it changes.
public struct WaitingNotice: Sendable {
  private var text: String?
  /// It has not been on the line yet, or something took its place unread.
  private var isDue = false

  public init() {}

  /// Whether the line says this, so that a failure may take its place.
  public func isShown(as error: String?) -> Bool { text != nil && error == text }

  /// Returns what the line says from now on.
  public mutating func report(_ new: String?, over error: String?) -> String? {
    guard new != text else { return error }
    let isShown = isShown(as: error)
    text = new
    isDue = false
    if error == nil || isShown { return new }
    isDue = new != nil
    return error
  }

  /// Call for every change of the line. Returns the notice if it goes there now.
  public mutating func lineChanged(from old: String?, to new: String?) -> String? {
    guard let text else { return nil }
    if old == text, new != text { isDue = new != nil }
    guard new == nil, isDue else { return nil }
    isDue = false
    return text
  }
}
