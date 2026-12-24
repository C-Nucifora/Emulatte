import AppKit
import PlayerCore

/// Each process knows when one of its windows is key. Only the manager reads
/// the text. Distributed notifications carry session IDs, PIDs and counts.
@MainActor
final class ClipboardSyncMonitor: NSObject {
  static let shared = ClipboardSyncMonitor()
  static let query = Notification.Name("org.local.emulatte.clipboard.query")
  static let changed = Notification.Name("org.local.emulatte.clipboard.changed")
  private static let state = Notification.Name("org.local.emulatte.clipboard.state")

  // NSPasteboard has no change notification. Twice a second keeps copy and
  // paste responsive without waking the key process on every display frame.
  private static let pollInterval: Duration = .milliseconds(500)
  private var changes = GuestClipboardChanges()
  private var poll: Task<Void, Never>?
  private var report: ((Int) -> Void)?
  private var launcherSession: UUID?

  private override init() {
    super.init()
    for name in [NSWindow.didBecomeKeyNotification, NSApplication.didBecomeActiveNotification] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(start), name: name, object: nil)
    }
    for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(stop), name: name, object: nil)
    }
  }

  func attachLauncher() {
    guard let record = SessionRecord.current(), launcherSession != record.id else { return }
    launcherSession = record.id
    let center = DistributedNotificationCenter.default()
    center.addObserver(
      self, selector: #selector(stateChanged(_:)), name: Self.state, object: record.id.uuidString)
    center.postNotificationName(
      Self.query, object: record.id.uuidString, userInfo: nil, deliverImmediately: true)
  }

  static func announce(session: UUID, enabled: Bool) {
    DistributedNotificationCenter.default().postNotificationName(
      state, object: session.uuidString, userInfo: ["enabled": enabled], deliverImmediately: true)
  }

  @objc private func stateChanged(_ note: Notification) {
    guard let launcherSession, note.object as? String == launcherSession.uuidString,
      note.userInfo?["enabled"] as? Bool == true
    else {
      observe(nil)
      return
    }
    guard report == nil else { return }
    observe { count in
      DistributedNotificationCenter.default().postNotificationName(
        Self.changed, object: launcherSession.uuidString,
        userInfo: ["pid": getpid(), "count": count], deliverImmediately: true)
    }
  }

  func observe(_ report: ((Int) -> Void)?) {
    stop()
    self.report = report
    start()
  }

  func skipCurrentChange() {
    if report != nil { changes.reset(to: NSPasteboard.general.changeCount) }
  }

  @objc private func stop() {
    poll?.cancel()
    poll = nil
  }

  @objc private func start() {
    guard let report, NSApp.isActive, NSApp.keyWindow != nil else { return }
    stop()
    skipCurrentChange()
    poll = Task {
      while !Task.isCancelled {
        do { try await Task.sleep(for: Self.pollInterval) } catch { return }
        guard NSApp.isActive, NSApp.keyWindow != nil else { return }
        let count = NSPasteboard.general.changeCount
        if changes.shouldRead(count, isKey: true) { report(count) }
      }
    }
  }
}
