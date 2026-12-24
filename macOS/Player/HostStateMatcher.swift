import AppKit
import PlayerCore
import SwiftUI

/// Sends the Mac's appearance, languages, time format and text size to Android
/// when a session starts and whenever one of them changes.
@MainActor
final class HostStateMatcher: NSObject, ObservableObject {
  private static let offKey = "hostStateOff"
  private static let resumeKey = "hostStateResume"
  private static let textSizeKey = "hostStateTextSize"

  @Published private(set) var following: HostStateFollowing {
    didSet {
      Self.save(following.off, key: Self.offKey)
      Self.save(following.pendingResume, key: Self.resumeKey)
    }
  }
  @Published var textSize: HostTextSize {
    didSet {
      UserDefaults.standard.set(textSize.rawValue, forKey: Self.textSizeKey)
      send()
    }
  }
  @Published private(set) var isSupported = true
  @Published private(set) var failure: String?

  private var session: GuestHostStateSession?
  private var appearanceObservation: NSKeyValueObservation?
  private var task: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var changed = false
  private var paused = false

  override init() {
    following = HostStateFollowing(
      off: Self.load(key: Self.offKey), pendingResume: Self.load(key: Self.resumeKey))
    textSize =
      UserDefaults.standard.string(forKey: Self.textSizeKey).flatMap(HostTextSize.init(rawValue:))
      ?? .standard
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(localeChanged),
      name: NSLocale.currentLocaleDidChangeNotification, object: nil)
  }

  private static func load(key: String) -> Set<GuestHostState.Item> {
    let names = UserDefaults.standard.stringArray(forKey: key) ?? []
    return Set(names.compactMap(GuestHostState.Item.init(rawValue:)))
  }

  private static func save(_ items: Set<GuestHostState.Item>, key: String) {
    UserDefaults.standard.set(items.map(\.rawValue).sorted(), forKey: key)
  }

  func connect(_ guest: GuestClient) {
    disconnect()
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

  func set(_ item: GuestHostState.Item, on: Bool) {
    following.set(item, on: on)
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
      let resume = following.pendingResume
      let result = await session.sync(following.outgoing(current()), resume: resume)
      // A cancelled request belongs to an earlier pause or session.
      guard !Task.isCancelled else { return }
      guard let result else {
        failures += 1
        continue
      }
      failures = 0
      following.received(result, resumed: resume)
      isSupported = result != .unsupported
      if case .rejected(let reason) = result { failure = reason } else { failure = nil }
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
      fontScale: textSize.fontScale)
  }

  /// The notification can arrive on any thread.
  @objc private nonisolated func localeChanged() {
    Task { @MainActor in self.send() }
  }
}

struct MatchMacSection: View {
  @ObservedObject var matcher: HostStateMatcher

  var body: some View {
    Section {
      toggle("Appearance", .appearance)
      toggle("Language and region", .languages)
      toggle("12 or 24-hour time", .hour24)
      toggle("Text size", .fontScale)
      Picker("Android text size", selection: $matcher.textSize) {
        ForEach(HostTextSize.allCases) { size in
          Text(size.label).tag(size)
        }
      }
      .disabled(!matcher.following.isOn(.fontScale))
    } header: {
      Text("Match this Mac")
    } footer: {
      Text(
        "If you change one of these in Android’s settings, the Mac leaves it alone. Turn its switch on again to match the Mac. Changing the language restarts open Android apps."
      )
      if !matcher.isSupported {
        Text("This Android image is too old to match the Mac. Use a newer build.")
      }
      if let failure = matcher.failure {
        Text(failure)
      }
    }
    // Android reports a change made there when it next hears from the Mac.
    .onAppear { matcher.send() }
  }

  private func toggle(_ title: String, _ item: GuestHostState.Item) -> some View {
    Toggle(
      isOn: Binding(
        get: { matcher.following.isOn(item) },
        set: { matcher.set(item, on: $0) }
      )
    ) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        if matcher.following.held.contains(item), !matcher.following.off.contains(item) {
          Text("Changed in Android.")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      }
    }
  }
}
