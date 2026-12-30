import AppKit
import PlayerCore

@MainActor
final class ClipboardSync: NSObject, ObservableObject {
  private static let instancesKey = InstancePreferences.clipboard
  // The guest checks for a closed watch once a second. Give it a chance
  // to release the single slot before reconnecting after a pause or restart.
  // Two of those checks, 2 s, is a guess at enough.
  private static let retryInterval: Duration = .seconds(2)

  @Published private(set) var enabled = false
  @Published private(set) var supported = true
  private var record: SessionRecord?
  private var session: GuestClipboardSession?
  private var instance: String?
  private var paused = false
  private let reads = ClipboardReadGate()
  private var watch: Task<Void, Never>?
  private var send: Task<Void, Never>?
  private var nextReport: (count: Int, pid: pid_t)?
  private var changes = GuestClipboardChanges()
  private var gate = ClipboardGate()
  private var isLauncher: ((NSRunningApplication) -> Bool)?

  override init() {
    super.init()
    let center = DistributedNotificationCenter.default()
    center.addObserver(
      self, selector: #selector(answer(_:)), name: ClipboardSyncMonitor.query, object: nil)
    center.addObserver(
      self, selector: #selector(changed(_:)), name: ClipboardSyncMonitor.changed, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(frontChanged),
      name: NSWorkspace.didActivateApplicationNotification, object: nil)
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(frontChanged), name: name, object: nil)
    }
  }

  @objc private func frontChanged() {
    var isFront = false
    if let app = NSWorkspace.shared.frontmostApplication, record != nil {
      isFront =
        app.processIdentifier == getpid()
        ? NSApp.keyWindow?.delegate is DisplayWindow : isLauncher?(app) == true
    }
    gate.androidWindow(isFront: isFront)
  }

  func connect(
    _ record: SessionRecord, instance: URL?,
    isLauncher: @escaping (NSRunningApplication) -> Bool
  ) {
    disconnect()
    self.record = record
    self.isLauncher = isLauncher
    session = GuestClipboardSession(guest: record.guest)
    self.instance = instance.flatMap { UUID(uuidString: $0.lastPathComponent)?.uuidString }
    enabled = self.instance.map { remembered.contains($0) } ?? false
    changes.reset(to: NSPasteboard.general.changeCount)
    start()
  }

  func disconnect() {
    stop()
    send = nil
    session = nil
    record = nil
    gate = ClipboardGate()
    instance = nil
    isLauncher = nil
    enabled = false
    supported = true
    paused = false
  }

  private var remembered: Set<String> {
    InstancePreferences.sharing(Self.instancesKey).value ?? []
  }

  func setEnabled(_ value: Bool) {
    guard record != nil, supported, enabled != value else { return }
    if let instance {
      let saved = RecoveredSettings.withUserAction {
        InstancePreferences.setSharing(value, for: instance, key: Self.instancesKey)
      }
      if value && !saved { return }
    }
    enabled = value
    if value {
      changes.reset(to: NSPasteboard.general.changeCount)
      start()
    } else {
      stop()
    }
  }

  func setPaused(_ value: Bool) {
    guard paused != value else { return }
    paused = value
    if value { stop() } else { start() }
  }

  private func stop() {
    watch?.cancel()
    watch = nil
    stopMonitoring()
  }

  private func start() {
    guard enabled, !paused, supported, watch == nil, let session else { return }
    watch = Task { [weak self] in
      while !Task.isCancelled {
        do {
          try await session.watch { [weak self] event in await self?.receive(event) }
        } catch {
          // Retry a busy slot or a lost stream. Never log clipboard data.
        }
        let available = await session.isSupported
        guard let self, !Task.isCancelled else { return }
        stopMonitoring()
        if !available {
          supported = false
          enabled = false
          return
        }
        do { try await Task.sleep(for: Self.retryInterval) } catch { return }
      }
    }
  }

  private func receive(_ event: GuestClipboardEvent) {
    guard !Task.isCancelled, let record else { return }
    switch event {
    case .ready:
      // Keep the count from before a pause. The copy that made the user open
      // an Android window often comes just before the resume.
      reads.start()
      ClipboardSyncMonitor.shared.observe { [weak self] report in
        self?.handle(report, from: getpid())
      }
      ClipboardSyncMonitor.announce(session: record.id, enabled: true)
    case .changed(_, let text):
      frontChanged()
      guard gate.accepts() else { return }
      let board = NSPasteboard.general
      board.prepareForNewContents(with: .currentHostOnly)
      if board.setString(text, forType: .string) { fromAndroid(board.changeCount) }
    case .disconnected:
      stopMonitoring()
    }
  }

  private func stopMonitoring() {
    nextReport = nil
    send?.cancel()
    guard reads.isWatching, let record else { return }
    reads.stop()
    if send == nil { changes.cancelRead() }
    ClipboardSyncMonitor.shared.observe(nil)
    ClipboardSyncMonitor.announce(session: record.id, enabled: false)
  }

  @objc private func answer(_ note: Notification) {
    guard reads.isWatching, let record, note.object as? String == record.id.uuidString else {
      return
    }
    ClipboardSyncMonitor.announce(session: record.id, enabled: true)
  }

  @objc private func changed(_ note: Notification) {
    guard let record, note.object as? String == record.id.uuidString,
      let pid = note.userInfo?["pid"] as? pid_t, pid != getpid(),
      let count = note.userInfo?["count"] as? Int
    else { return }
    let isFromAndroid = note.userInfo?["fromAndroid"] as? Bool == true
    handle(
      ClipboardSyncMonitor.Report(count: count, isFromAndroid: isFromAndroid), from: pid)
  }

  private func handle(_ report: ClipboardSyncMonitor.Report, from pid: pid_t) {
    if report.isFromAndroid {
      if reads.isWatching, NSPasteboard.general.changeCount == report.count {
        fromAndroid(report.count)
      }
    } else {
      forward(report.count, from: pid)
    }
  }

  private func fromAndroid(_ count: Int) {
    nextReport = nil
    send?.cancel()
    changes.reset(to: count)
  }

  private func isFrontmost(_ pid: pid_t) -> Bool {
    if pid == getpid() { return NSApp.isActive && NSApp.keyWindow != nil }
    guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid else {
      return false
    }
    return isLauncher?(app) == true
  }

  private func forward(_ count: Int, from pid: pid_t) {
    guard let record, let session, reads.isWatching, isFrontmost(pid) else { return }
    let board = NSPasteboard.general
    guard board.changeCount == count else { return }
    // A window can report another copy while the pasteboard owner supplies
    // text. Keep the latest report until both the read and guest write finish.
    if reads.isReading || send != nil {
      nextReport = (count, pid)
      return
    }
    let text = reads.read {
      guard changes.shouldRead(count) else { return nil }
      guard let items = board.pasteboardItems, items.count == 1,
        let item = items.first, TextTransfer.canSyncToAndroid(item),
        let text = item.string(forType: .string), GuestClipboardChanges.fits(text)
      else {
        changes.finishRead(count, handled: true)
        return nil
      }
      guard board.changeCount == count, isFrontmost(pid) else {
        changes.finishRead(count, handled: false)
        return nil
      }
      return text
    }
    guard let text else {
      // A provider that changes the board on every read must not grow the stack.
      if nextReport != nil { Task { forwardNextReport() } }
      return
    }
    send = Task {
      let handled: Bool
      if !Task.isCancelled, isFrontmost(pid), board.changeCount == count {
        handled = await record.guest.forwardClipboardText(text) {
          self.reads.isWatching && self.isFrontmost(pid) && board.changeCount == count
        }
      } else {
        handled = false
      }
      guard self.session === session else { return }
      changes.finishRead(count, handled: handled)
      send = nil
      forwardNextReport()
    }
  }

  private func forwardNextReport() {
    guard let nextReport else { return }
    self.nextReport = nil
    forward(nextReport.count, from: nextReport.pid)
  }
}
