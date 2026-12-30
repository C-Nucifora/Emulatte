import AppKit
import PlayerCore
import UserNotifications

/// Shows new Android notifications on the Mac after the user turns this on.
/// Keep the Android ID in memory. Notification Center sees only the local identifier.
@MainActor
final class NotificationRelay: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
  private struct Content: Equatable {
    let package: String
    let app: String
    let title: String
    let text: String
  }

  /// One Android notification. Its macOS identifier is never reused, so work
  /// left over from a removed alert cannot withdraw a newer one.
  private final class Alert {
    let identifier = NotificationRelay.prefix + UUID().uuidString
    var latest: Content
    var shown: Content?
    var delivering = false

    init(_ content: Content) { latest = content }
  }

  private static let ready = Notification.Name("org.local.emulatte.notificationWindowReady")
  private nonisolated static let category = "org.local.emulatte.android"
  private static let instancesKey = InstancePreferences.notifications
  private nonisolated static let prefix = "org.local.emulatte.relay."
  private static let offline = "Start Android to use notifications."
  private static let off = "Android notifications are off."
  private static let resume = "Resume Android to receive notifications."
  private static let on = "New Android notifications appear on this Mac."
  private static let crowded =
    "Some Android notifications were not shown because an app posted too many."
  private static let macAccess =
    "Allow notifications for Emulatte in System Settings, then turn this on again."
  private static let androidAccess =
    "In Android System, allow notification access for Emulatte Guest Service. Then turn this on again."

  @Published private(set) var status = NotificationRelay.offline
  @Published private(set) var enabled = false

  private var session: SessionRecord?
  private var instance: String?
  private var task: Task<Void, Never>?
  /// Changes whenever work stops, so a late reply cannot act for a new run.
  private var run = UUID()
  private var listening = false
  private var paused = false
  private var alerts: [String: Alert] = [:]
  private var gate = AlertGate()
  private var responses = AlertResponses()

  override init() {
    super.init()
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(windowReady(_:)), name: Self.ready, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(becameActive), name: NSApplication.didBecomeActiveNotification,
      object: nil)
  }

  /// UNUserNotificationCenter raises an exception outside an app bundle.
  private var isMainApp: Bool {
    Bundle.main.bundleIdentifier == PlayerPaths.identifier
      && Bundle.main.bundleURL.pathExtension == "app"
  }

  /// Pass the managed instance's folder to remember the choice for that VM.
  /// Without it the user opts in again each session.
  func connect(_ record: SessionRecord, instance folder: URL? = nil) {
    guard session?.id != record.id else { return }
    halt()
    session = record
    instance = folder.flatMap { UUID(uuidString: $0.lastPathComponent)?.uuidString }
    paused = false
    enabled = false
    status = Self.off
    guard isMainApp else { return }
    Task { await removeLeftovers() }
    if let instance, remembered.contains(instance) { follow(record.guest) }
  }

  func disconnect() {
    halt()
    session = nil
    instance = nil
    enabled = false
    status = Self.offline
  }

  /// Call with true before the VM pauses and with false once it runs again or
  /// the pause fails. The choice survives a pause, but the alerts do not. A
  /// paused Android cannot take them back.
  func setPaused(_ value: Bool) {
    guard let session, paused != value else { return }
    paused = value
    if !value {
      if enabled { follow(session.guest) }
    } else if enabled || task != nil {
      // This also abandons a Turn On request that is still waiting for access.
      halt()
      status = enabled ? Self.resume : Self.off
    }
  }

  /// Call only from a user's click. This can show the macOS permission prompt.
  func enable(showAndroid: @escaping @MainActor () throws -> Void) {
    guard !enabled else { return }
    guard let guest = session?.guest else {
      status = Self.offline
      return
    }
    guard !paused else {
      status = Self.resume
      return
    }
    guard isMainApp else {
      status = "Open the Emulatte app to use notifications."
      return
    }
    beginEnabling { [self] run in
      do {
        guard try await Self.requestAuthorization() else {
          if run == self.run { turnOff(Self.macAccess) }
          return
        }
        guard run == self.run else { return }
        var allowed = try await guest.notificationAccess(request: false)
        guard run == self.run else { return }
        if !allowed {
          try showAndroid()
          status = Self.androidAccess
          allowed = try await guest.notificationAccess(request: true)
          guard run == self.run else { return }
        }
        guard allowed else {
          turnOff(Self.androidAccess)
          return
        }
        if let instance {
          let saved = RecoveredSettings.withUserAction {
            InstancePreferences.setSharing(true, for: instance, key: Self.instancesKey)
          }
          guard saved else { return }
        }
        follow(guest)
      } catch {
        guard run == self.run else { return }
        let denied = (error as? UNError)?.code == .notificationsNotAllowed
        if denied {
          turnOff(Self.macAccess)
        } else {
          if let session, session.refreshRate != nil {
            EngineLog.recordWindowFailure(error, in: session.runtime)
          }
          let reason = BootFailure.connection(error, labels: .current)
          turnOff("Could not turn on notifications. \(reason)")
        }
      }
    }
  }

  @discardableResult
  func beginEnabling(_ check: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never>? {
    guard task == nil else { return nil }
    status = "Checking notification access…"
    let run = run
    task = Task {
      await check(run)
      // A failed save leaves this run in place. Let Turn On try again.
      guard run == self.run else { return }
      task = nil
      status = Self.off
    }
    return task
  }

  func disable() {
    RecoveredSettings.withUserAction { turnOff(session == nil ? Self.offline : Self.off) }
  }

  private var remembered: Set<String> {
    InstancePreferences.sharing(Self.instancesKey).value ?? []
  }

  /// A lost permission also forgets the choice. Restoring it later must not
  /// start showing alerts until the user turns this on again.
  private func turnOff(_ reason: String) {
    halt()
    if let instance { InstancePreferences.setSharing(false, for: instance, key: Self.instancesKey) }
    enabled = false
    status = reason
  }

  private func halt() {
    run = UUID()
    task?.cancel()
    task = nil
    clear()
  }

  private func clear() {
    listening = false
    Self.withdraw(alerts.values.map(\.identifier))
    alerts.removeAll()
    gate.removeAll()
    responses.removeAll()
  }

  private func follow(_ guest: GuestClient, after delay: Duration = .zero) {
    halt()
    enabled = true
    status = "Connecting to Android notifications…"
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    center.setNotificationCategories([
      UNNotificationCategory(
        identifier: Self.category, actions: [], intentIdentifiers: [], options: .customDismissAction)
    ])
    let run = run
    task = Task { [weak self] in
      do {
        try await Task.sleep(for: delay)
        while true {
          do {
            guard try await self?.checkAccess(guest, run: run) == true else { return }
            try await guest.watchNotifications { [weak self] event in
              await self?.receive(event, from: guest, run: run)
            }
          } catch is NotificationAccessRevoked {
            if self?.run == run { self?.turnOff(Self.androidAccess) }
            return
          } catch GuestError.rejected(let reason) {
            // Losing access between the check and the watch also lands here.
            if (try? await self?.checkAccess(guest, run: run)) != false {
              self?.reject(reason, run: run)
            }
            return
          } catch {
            // The guest service may be restarting. Check access again below.
          }
          try Task.checkCancellation()
          self?.connectionLost(run: run)
          try await Task.sleep(for: .seconds(2))
        }
      } catch { return }
    }
  }

  private func checkAccess(_ guest: GuestClient, run: UUID) async throws -> Bool {
    let mac = await Self.isAuthorized()
    guard run == self.run else { return false }
    guard mac else {
      turnOff(Self.macAccess)
      return false
    }
    let android = try await guest.notificationAccess(request: false)
    guard run == self.run else { return false }
    guard android else {
      turnOff(Self.androidAccess)
      return false
    }
    return true
  }

  /// The user may have just changed access in System Settings. A pause or
  /// reconnect overtaking this check is fine, as both check again.
  @objc private func becameActive() {
    guard enabled else { return }
    let run = run
    Task {
      let authorized = await Self.isAuthorized()
      if run == self.run, !authorized { turnOff(Self.macAccess) }
    }
  }

  private func connectionLost(run: UUID) {
    guard run == self.run else { return }
    clear()
    status = "Reconnecting to Android notifications…"
  }

  /// Retrying cannot fix a refused request, such as one an older guest service
  /// does not know. Keep the choice for the next session.
  private func reject(_ reason: String, run: UUID) {
    guard run == self.run else { return }
    halt()
    enabled = false
    status = reason
  }

  /// Must not wait for macOS. The next event may take back this one.
  private func receive(_ event: GuestNotification, from guest: GuestClient, run: UUID) {
    guard run == self.run else { return }
    switch event {
    case .ready:
      listening = true
      status = Self.on
    case .posted(let id, let package, let label, let title, let text):
      // Anything before ready was already in Android's shade.
      guard listening else { return }
      guard gate.admit(id, package: package) else {
        status = Self.crowded
        return
      }
      show(
        Content(
          package: package, app: AlertGate.title(label: label, package: package), title: title,
          text: text), id: id)
    case .removed(let id):
      gate.remove(id)
      responses.remove(id)
      if let alert = alerts.removeValue(forKey: id) { Self.withdraw([alert.identifier]) }
    case .disconnected:
      // Older guests also send this after the user revokes access.
      follow(guest, after: .seconds(2))
    }
  }

  func removeAlerts(for package: String) {
    let ids = gate.remove(package: package, responses: &responses)
    Self.withdraw(ids.compactMap { alerts.removeValue(forKey: $0)?.identifier })
  }

  private func show(_ content: Content, id: String) {
    let alert = alerts[id] ?? Alert(content)
    alerts[id] = alert
    alert.latest = content
    guard !alert.delivering, alert.shown != content else { return }
    alert.delivering = true
    Task { await deliver(alert, id: id) }
  }

  /// Sends one version at a time so an older one cannot land last. An update
  /// that arrives meanwhile goes out on the next pass. Anything that clears
  /// `alerts` ends this work.
  private func deliver(_ alert: Alert, id: String) async {
    defer { alert.delivering = false }
    while alert.shown != alert.latest {
      // Only the newest version goes out after a wait, so a busy progress bar loses nothing.
      let delay = gate.delay(package: alert.latest.package)
      if delay > .zero {
        try? await Task.sleep(for: delay)
        guard alerts[id] === alert else { return }
        continue
      }
      let authorized = await Self.isAuthorized()
      guard alerts[id] === alert else { return }
      guard authorized else {
        turnOff(Self.macAccess)
        return
      }
      let content = alert.latest
      let quiet = alert.shown != nil || responses.wasCleared(id)
      let run = run
      do {
        try await Self.add(content, identifier: alert.identifier, isUpdate: quiet)
      } catch {
        switch NotificationFailure.action(
          attempted: content, latest: alerts[id] === alert ? alert.latest : nil,
          denied: (error as? UNError)?.code == .notificationsNotAllowed, sameRun: run == self.run)
        {
        case .ignore: return
        case .turnOff:
          turnOff(Self.macAccess)
          return
        case .retryLatest: continue
        case .withdraw:
          // The old text no longer describes the Android notification.
          Self.withdraw([alert.identifier])
          alerts[id] = nil
          gate.remove(id)
          // A later update to the same Android alert should still arrive quietly.
          if quiet { responses.clear(id) }
          status = "macOS could not show an Android notification."
          return
        }
      }
      // A removal can overtake an add that is still on its way to macOS.
      guard alerts[id] === alert else {
        Self.withdraw([alert.identifier])
        return
      }
      alert.shown = content
      status = Self.on
    }
  }

  /// No session of this copy exists at launch, so every alert it finds was left by
  /// a run that ended without clearing it. A copy that manages Android shows its
  /// own alerts under the same identifiers' prefix, so leave them all to it.
  @discardableResult
  func removeLeftoversAtLaunch(
    holdsLauncherLock: Bool, managedElsewhere: Bool,
    delivered: @escaping @Sendable () async -> [String] = { await NotificationRelay.delivered() },
    withdraw: @escaping @MainActor ([String]) -> Void = { NotificationRelay.withdraw($0) }
  ) -> Task<Void, Never>? {
    guard holdsLauncherLock, !managedElsewhere else { return nil }
    return Task { await removeLeftovers(delivered: delivered, withdraw: withdraw) }
  }

  /// A leftover is an alert of ours in Notification Center that this run does not
  /// show. A crash leaves them behind.
  private func removeLeftovers(
    delivered: @Sendable () async -> [String] = { await NotificationRelay.delivered() },
    withdraw: @MainActor ([String]) -> Void = { NotificationRelay.withdraw($0) }
  ) async {
    let found = await delivered()
    // Read after the wait. An alert shown meanwhile is not a leftover.
    let current = Set(alerts.values.map(\.identifier))
    withdraw(found.filter { $0.hasPrefix(Self.prefix) && !current.contains($0) })
  }

  private func isCurrent(_ identifier: String) -> Bool {
    alerts.values.contains { $0.identifier == identifier }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    let quiet = notification.request.content.interruptionLevel == .passive
    guard await isCurrent(notification.request.identifier) else { return [] }
    return quiet ? .list : [.banner, .list, .sound]
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    let dismiss: Bool
    switch response.actionIdentifier {
    case UNNotificationDefaultActionIdentifier: dismiss = false
    case UNNotificationDismissActionIdentifier: dismiss = true
    default: return
    }
    await respond(to: response.notification.request.identifier, dismiss: dismiss)
  }

  private func respond(to identifier: String, dismiss: Bool) async {
    guard listening, let session,
      let (id, alert) = alerts.first(where: { $0.value.identifier == identifier })
    else { return }
    if dismiss {
      alerts[id] = nil
      gate.remove(id)
      responses.clear(id)
      let run = run
      do {
        try await session.guest.dismissNotification(id)
      } catch {
        if self.run == run, listening {
          status = "Android could not dismiss this notification."
        }
      }
      return
    }

    guard let model = (NSApp.delegate as? LibraryDelegate)?.model,
      model.session.record?.id == session.id, model.session.ready
    else { return }
    let package = alert.latest.package
    let apps = model.session.library.filter { $0.package.utf8.elementsEqual(package.utf8) }
    let running = model.session.runningApps.compactMap { Self.launcherID($0) }
    guard let app = apps.first(where: { running.contains($0.id) }) ?? apps.first else {
      status = "This notification has no app in the library."
      return
    }
    // Launch Services asks an existing launcher to show its window. A new launcher
    // must finish its normal Android launch before the content intent can run.
    if responses.click(id, app: app) { model.launch(app) }
  }

  private static func launcherID(_ process: NSRunningApplication) -> GuestApp.ID? {
    guard let url = process.bundleURL, let info = Bundle(url: url)?.infoDictionary,
      let package = info["PlayerPackage"] as? String, let activity = info["PlayerActivity"] as? String
    else { return nil }
    return GuestApp.ID(package: package, activity: activity)
  }

  /// Called in the launcher process. Never broadcast the notification ID or its content.
  static func windowReady(port: Int) {
    DistributedNotificationCenter.default().postNotificationName(
      ready, object: "\(getpid()):\(port)", userInfo: nil, deliverImmediately: true)
  }

  @objc private func windowReady(_ note: Notification) {
    guard listening, let session, let message = note.object as? String,
      let model = (NSApp.delegate as? LibraryDelegate)?.model
    else { return }
    let parts = message.split(separator: ":")
    guard parts.count == 2, let pid = pid_t(parts[0]), let port = Int(parts[1]), port > 0,
      let launcher = model.session.runningApps.first(where: { $0.processIdentifier == pid }),
      let appID = Self.launcherID(launcher),
      DisplayLease.owns(port: port, session: session.id, pid: pid)
    else { return }
    for (id, app) in responses.windowReady(for: appID) {
      guard let alert = alerts[id] else { continue }
      Task {
        do {
          let displays = try await session.guest.displays().filter { $0.port == port }
          guard alerts[id] === alert, model.session.runningApps.contains(launcher),
            displays.count == 1, let display = displays.first, display.id > 0,
            DisplayLease.owns(port: port, session: session.id, pid: pid)
          else { return }
          try await session.guest.openNotification(id, app: app, display: display.id)
        } catch {
          if alerts[id] === alert { status = "Android could not open this notification." }
        }
      }
    }
  }

  private nonisolated static func requestAuthorization() async throws -> Bool {
    try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
  }

  private nonisolated static func isAuthorized() async -> Bool {
    await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
      == .authorized
  }

  nonisolated static func delivered() async -> [String] {
    // UNUserNotificationCenter raises an exception outside an app bundle.
    guard Bundle.main.bundleIdentifier == PlayerPaths.identifier,
      Bundle.main.bundleURL.pathExtension == "app"
    else { return [] }
    return await UNUserNotificationCenter.current().deliveredNotifications()
      .map(\.request.identifier).filter { $0.hasPrefix(prefix) }
  }

  private nonisolated static func add(
    _ alert: Content, identifier: String, isUpdate: Bool
  ) async throws {
    let content = UNMutableNotificationContent()
    content.title = alert.app
    content.subtitle = alert.title
    content.body = alert.title.isEmpty && alert.text.isEmpty ? "New notification" : alert.text
    content.categoryIdentifier = category
    content.threadIdentifier = alert.package
    // Android reposts the same notification for progress and other changes.
    if isUpdate { content.interruptionLevel = .passive } else { content.sound = .default }
    try await UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
  }

  nonisolated static func withdraw(_ identifiers: [String]) {
    guard !identifiers.isEmpty else { return }
    let center = UNUserNotificationCenter.current()
    center.removePendingNotificationRequests(withIdentifiers: identifiers)
    center.removeDeliveredNotifications(withIdentifiers: identifiers)
  }
}
