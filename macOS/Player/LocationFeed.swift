import EngineClient
import Foundation
import PlayerCore

/// Feeds Android the location chosen for the running instance. The decisions are
/// in `LocationFeedMachine`. This carries them out.
///
/// Nothing here logs a position or shows an engine error, which would repeat one.
@MainActor
final class LocationFeed: ObservableObject {
  @Published private(set) var machine = LocationFeedMachine()
  private let store = LocationChoiceStore()
  private var instanceKey: String?
  private var control: EngineControl?
  private var guest: GuestClient?
  private var source: LocationSource?
  private var flushTask: Task<Void, Never>?
  private var androidTask: Task<Void, Never>?

  private static let trustsSavedChoice = SystemSignatures().isDevelopmentBuild
  /// The instances the user chose the Mac's location for since the app opened.
  private var sharesMac: Set<String> = []

  private static var hasUsageDescription: Bool {
    let description =
      Bundle.main.object(forInfoDictionaryKey: "NSLocationUsageDescription") as? String
    return !(description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  func forget(_ id: UUID) { sharesMac.remove(id.uuidString) }

  /// Android is ready, on an engine this app started.
  func attach(control: EngineControl, guest: GuestClient, instance: URL?) {
    detach()
    self.control = control
    self.guest = guest
    instanceKey = instance.flatMap { UUID(uuidString: $0.lastPathComponent)?.uuidString }
    let stored = (instanceKey.map { store[$0] } ?? LocationChoice())
      .restored(isTrusted: Self.trustsSavedChoice || instanceKey.map(sharesMac.contains) == true)
    run(machine.attach(stored, authorization: authorization()))
  }

  func setMode(_ mode: LocationMode) {
    var next = machine.choice
    next.mode = mode
    RecoveredSettings.withUserAction { run(machine.choose(next, authorization: authorization())) }
  }

  func use(_ place: LocationPlace) {
    let next = LocationChoice(mode: .fixed, place: place)
    RecoveredSettings.withUserAction { run(machine.choose(next, authorization: authorization())) }
  }

  func suspend() {
    // A paused guest cannot answer.
    androidTask?.cancel()
    run(machine.suspend())
  }

  func resume() {
    run(machine.resume(authorization: authorization()))
  }

  func detach() {
    androidTask?.cancel()
    run(machine.detach())
    source = nil
    control = nil
    guest = nil
    instanceKey = nil
  }

  private func authorization() -> LocationAuthorization {
    guard Self.hasUsageDescription else { return .missingUsageDescription }
    return locationSource().authorization
  }

  private func locationSource() -> LocationSource {
    if let source { return source }
    let created = LocationSource()
    created.onAuthorization = { [weak self] authorization in
      guard let self else { return }
      self.run(self.machine.authorizationChanged(authorization))
    }
    created.onFix = { [weak self] fix in
      guard let self else { return }
      self.run(self.machine.macFix(fix, at: .now))
    }
    source = created
    return created
  }

  private func run(_ effects: [LocationEffect]) {
    for effect in effects {
      switch effect {
      case .send(let command):
        let current = machine.run
        control?.post(command) { [weak self] result in
          guard case .failure = result else { return }
          Task { @MainActor in self?.machine.sendFailed(in: current) }
        }
      case .setAndroidLocation(let enabled):
        switchAndroidLocation([enabled])
      case .resetAndroidLocation:
        switchAndroidLocation([false, true])
      case .requestPermission:
        locationSource().requestPermission()
      case .startUpdates:
        locationSource().start()
      case .stopUpdates:
        source?.stop()
        flushTask?.cancel()
      case .flush(let delay):
        flushTask = Task { [weak self] in
          try? await Task.sleep(for: delay)
          guard let self, !Task.isCancelled else { return }
          self.run(self.machine.flush(at: .now))
        }
      case .remember(let choice):
        if let instanceKey {
          if choice.mode == .mac { sharesMac.insert(instanceKey) } else { sharesMac.remove(instanceKey) }
          store[instanceKey] = choice
        }
      }
    }
  }

  /// Only the newest request matters, and they must reach Android in order.
  private func switchAndroidLocation(_ steps: [Bool]) {
    guard let guest else { return }
    let previous = androidTask
    previous?.cancel()
    androidTask = Task { [weak self] in
      await previous?.value
      await LocationSwitcher.run(steps) {
        try await guest.setLocationEnabled($0)
      } answered: { enabled, answer in
        self?.machine.androidAnswered(enabled: enabled, answer)
      }
    }
  }
}
