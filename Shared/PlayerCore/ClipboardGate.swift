/// Whether Android may replace the Mac's clipboard now.
///
/// Any Android app can set Android's clipboard, even one nobody is looking at.
/// While the person works in a Mac app, that could swap the address or command
/// they are about to paste. So a change counts only while an Android window is
/// in front, or just after, because the text of a quick copy and Cmd-Tab arrives
/// a moment late. Any other change is dropped and not kept for later. By then
/// the Mac's clipboard may hold what the person switched windows to paste.
public struct ClipboardGate: Sendable {
  /// The time a copied text may take to arrive after the person switches away.
  static let grace = Duration.seconds(1)

  private var isFront = false
  private var left: ContinuousClock.Instant?

  public init() {}

  public mutating func androidWindow(
    isFront: Bool, at now: ContinuousClock.Instant = .now
  ) {
    if self.isFront, !isFront { left = now }
    self.isFront = isFront
  }

  public func accepts(at now: ContinuousClock.Instant = .now) -> Bool {
    isFront || left.map { now - $0 < Self.grace } == true
  }
}
