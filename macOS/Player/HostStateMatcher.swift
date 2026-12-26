import AppKit
import PlayerCore
import SwiftUI

/// Sends the Mac's appearance, languages, time format, text size, motion and
/// contrast to Android when a session starts and whenever one of them changes.
@MainActor
final class HostStateMatcher: NSObject, ObservableObject {
  private static let textSizeKey = "hostStateTextSize"

  @Published private(set) var following = HostStateFollowing() {
    didSet {
      if let instance { store[instance] = following }
    }
  }
  /// The instance these switches belong to, running or not. An engine that
  /// Emulatte did not start has none, so its switches last for one session.
  @Published private(set) var instance: UUID?
  @Published private(set) var isConnected = false
  @Published var textSize: HostTextSize {
    didSet {
      UserDefaults.standard.set(textSize.rawValue, forKey: Self.textSizeKey)
      send()
    }
  }
  @Published private(set) var isSupported = true
  @Published private(set) var failure: String?

  private let store = HostStateStore()
  private var session: GuestHostStateSession?
  private var appearanceObservation: NSKeyValueObservation?
  private var task: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var changed = false
  private var paused = false

  override init() {
    textSize =
      UserDefaults.standard.string(forKey: Self.textSizeKey).flatMap(HostTextSize.init(rawValue:))
      ?? .standard
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(hostSettingChanged),
      name: NSLocale.currentLocaleDidChangeNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(hostSettingChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  /// Shows the switches of the instance that runs now or would start next.
  func select(_ next: UUID?) {
    guard next != instance else { return }
    // Loading must not write to either instance.
    instance = nil
    following = next.map { store[$0] } ?? HostStateFollowing()
    instance = next
  }

  func connect(_ guest: GuestClient) {
    disconnect()
    if instance == nil { following = HostStateFollowing() }
    isConnected = true
    session = GuestHostStateSession(guest: guest)
    appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
      // The new value is in place by the time the main actor runs this.
      Task { @MainActor in self?.send() }
    }
    send()
  }

  func disconnect() {
    pause()
    paused = false
    session = nil
    isConnected = false
    appearanceObservation = nil
    following.disconnected()
    isSupported = true
    failure = nil
  }

  /// A paused guest cannot answer. `resume` sends whatever changed meanwhile.
  func pause() {
    paused = true
    changed = false
    task?.cancel()
    task = nil
    retry?.cancel()
    retry = nil
  }

  func resume() {
    paused = false
    send()
  }

  func set(_ items: [GuestHostState.Item], on: Bool) {
    var next = following
    for item in items { next.set(item, on: on) }
    RecoveredSettings.withUserAction { following = next }
    send()
  }

  /// One request at a time, so an older one can never overtake a newer one.
  func send() { send(failures: 0) }

  /// `failures` counts the attempts in a row that Android did not answer.
  private func send(failures: Int) {
    guard session != nil, !paused else { return }
    retry?.cancel()
    retry = nil
    changed = true
    guard task == nil else { return }
    task = Task { [weak self] in await self?.deliver(failures: failures) }
  }

  private func deliver(failures: Int) async {
    var failures = failures
    while changed, !Task.isCancelled, let session {
      changed = false
      let resume = following.resume
      let result = await session.sync(
        following.outgoing(current()), resume: Set(resume.keys))
      // A cancelled request belongs to an earlier pause or session.
      guard !Task.isCancelled else { return }
      guard let result else {
        failures += 1
        continue
      }
      failures = 0
      following.received(result, resumed: resume)
      isSupported = result != .unsupported
      if case .rejected(let reason) = result { failure = AndroidMessage.quoted(reason) } else { failure = nil }
    }
    // Once cancelled, `task` may already belong to a newer request.
    guard !Task.isCancelled else { return }
    task = nil
    if failures > 0 { sendAgain(failures: failures) }
  }

  /// A pause, a disconnect or a newer change ends the wait.
  private func sendAgain(failures: Int) {
    retry = Task { [weak self] in
      let delay = GuestClockSession.retryDelay(afterFailures: failures)
      do { try await Task.sleep(for: delay) } catch { return }
      guard !Task.isCancelled else { return }
      self?.send(failures: failures)
    }
  }

  private func current() -> GuestHostState {
    let locale = Locale.autoupdatingCurrent
    let languages = GuestHostState.languageTags(
      preferred: Locale.preferredLanguages, region: locale.region?.identifier)
    let pattern = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale)
    let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    return GuestHostState(
      appearance: dark ? .dark : .light,
      languages: languages.isEmpty ? nil : languages,
      hour24: pattern.map(GuestHostState.uses24Hour(pattern:)),
      fontScale: textSize.fontScale,
      reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
  }

  /// The notification can arrive on any thread.
  @objc private nonisolated func hostSettingChanged() {
    Task { @MainActor in self.send() }
  }
}

struct MatchMacSection: View {
  @ObservedObject var matcher: HostStateMatcher

  private var canEdit: Bool { matcher.instance != nil || matcher.isConnected }

  var body: some View {
    Section {
      Group {
        toggle("Appearance", [.appearance])
        toggle("Text size", [.fontScale])
        toggle("Language and region", [.languages])
        toggle("12 or 24-hour time", [.hour24])
        toggle("Reduce Motion and Increase Contrast", [.reduceMotion, .increaseContrast])
      }
      .disabled(!canEdit)
      Picker("Android text size", selection: $matcher.textSize) {
        ForEach(HostTextSize.allCases) { size in
          Text(size.label).tag(size)
        }
      }
      .disabled(!canEdit || !matcher.following.isOn(.fontScale))
    } header: {
      Text("Match this Mac")
    } footer: {
      RuntimeFooter {
        if !canEdit { Text("Start Android once to choose what it matches.") }
        Text(
          "Language and region, and the time format, are off until you turn them on. Every Android app can read them. Each Android instance has its own switches."
        )
        .accessibilityIdentifier("runtime-footer-region")
        Text(
          "Reduce Motion and Increase Contrast start on. Android apps can see both of these settings."
        )
        .accessibilityIdentifier("runtime-footer-motion")
        Text(
          "If you change one of these in Android’s settings, the Mac leaves it alone. Turn its switch on again to match the Mac. Changing the language restarts open Android apps."
        )
        .accessibilityIdentifier("runtime-footer-language")
        if !matcher.isSupported {
          Text("Update Android to match settings on this Mac.")
        }
        if let failure = matcher.failure {
          Text(failure)
        }
      }
    }
    // Android reports a change made there when it next hears from the Mac.
    .onAppear { matcher.send() }
  }

  private func toggle(_ title: String, _ items: [GuestHostState.Item]) -> some View {
    Toggle(
      isOn: Binding(
        get: { items.allSatisfy(matcher.following.isOn) },
        set: { matcher.set(items, on: $0) }
      )
    ) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        if let note = note(items) {
          Text(note)
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private func note(_ items: [GuestHostState.Item]) -> String? {
    let on = items.filter { !matcher.following.off.contains($0) }
    if on.contains(where: matcher.following.unsupported.contains) {
      return "This Android image is too old to match these. Use a newer build."
    }
    let held = on.filter(matcher.following.held.contains)
    if held.isEmpty { return nil }
    // One switch covers two settings, so say which of them Android keeps.
    if held.count < items.count {
      let name = held[0] == .reduceMotion ? "Reduce Motion" : "Increase Contrast"
      return "\(name) changed in Android."
    }
    return "Changed in Android."
  }
}
