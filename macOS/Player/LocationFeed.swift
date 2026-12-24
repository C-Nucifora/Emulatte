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

  private static var hasUsageDescription: Bool {
    let description =
      Bundle.main.object(forInfoDictionaryKey: "NSLocationUsageDescription") as? String
    return !(description ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// Android is ready, on an engine this app started.
  func attach(control: EngineControl, guest: GuestClient, instance: URL?) {
    detach()
    self.control = control
    self.guest = guest
    instanceKey = instance.flatMap { UUID(uuidString: $0.lastPathComponent)?.uuidString }
    let stored = instanceKey.map { store[$0] } ?? LocationChoice()
    run(machine.attach(stored, authorization: authorization()))
  }

  func setMode(_ mode: LocationMode) {
    var next = machine.choice
    next.mode = mode
    run(machine.choose(next, authorization: authorization()))
  }

  func use(_ place: LocationPlace) {
    let next = LocationChoice(mode: .fixed, place: place)
    run(machine.choose(next, authorization: authorization()))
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
        control?.post(command) { [weak self] result in
          guard case .failure = result else { return }
          Task { @MainActor in self?.machine.sendFailed() }
        }
      case .setAndroidLocation(let enabled):
        setAndroidLocation(enabled)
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
        if let instanceKey { store[instanceKey] = choice }
      }
    }
  }

  /// Only the newest request matters, and they must reach Android in order.
  private func setAndroidLocation(_ enabled: Bool) {
    guard let guest else { return }
    let previous = androidTask
    previous?.cancel()
    androidTask = Task { [weak self] in
      await previous?.value
      guard !Task.isCancelled else { return }
      let answer: AndroidLocationSetting
      do {
        answer = try await guest.setLocationEnabled(enabled) == .applied ? .applied : .unsupported
      } catch {
        answer = .failed
      }
      guard let self, !Task.isCancelled else { return }
      self.machine.androidAnswered(enabled: enabled, answer)
    }
  }
}
