import EngineClient
import Foundation
import Observation

/// Keeps the engine's microphone and the switch in Sharing in step.
///
/// The switch shows the user's choice. The status says when Android has
/// confirmed it. Commands go out on the main actor in decision order.
@MainActor
@Observable
public final class MicrophoneSharing {
  public typealias Send = (_ on: Bool, _ answered: @escaping EngineControl.Completion) -> Void

  static let offline = "Start Android to share the microphone."
  static let off = "Android records silence."
  static let stopping = "Turning off microphone…"
  static let on = "Android can record from this Mac's microphone."
  static let paused = "Resume Android to share the microphone."
  static let willResume = "Android is paused. Sharing continues when you resume."
  static let denied =
    "Allow microphone access for Emulatte in System Settings, then turn this on again."
  static let needsNewerBuild = "Microphone sharing needs a newer build of Emulatte."
  static let stuck =
    "Android did not confirm that the microphone is off. Stop Android to be sure it can no longer record."

  /// The user's choice for this session. It outlasts a pause.
  public private(set) var chosen = false
  /// Waiting for macOS or the engine to turn sharing on.
  public private(set) var busy = false
  public var status: String {
    if stop?.unconfirmed == true { return Self.stuck }
    return message ?? (stop == nil ? Self.off : Self.stopping)
  }

  /// A pause cancels a pending permission request but may send no new order.
  /// Keep the last stop's answer until another order or the end of the session.
  private struct Stop {
    let order: Int
    var unconfirmed = false
  }
  private var stop: Stop?
  private var message: String? = MicrophoneSharing.offline

  @ObservationIgnored private let access: () -> CameraAccess
  @ObservationIgnored private let requestAccess: () async -> Bool
  @ObservationIgnored private let labels: RuntimeLabels
  @ObservationIgnored private let timeout: Duration
  @ObservationIgnored private var send: Send?
  @ObservationIgnored private var running = false
  /// The engine's last order was to record, whether or not it has answered.
  @ObservationIgnored private var orderedOn = false
  /// Answers and permissions for an older order change nothing.
  @ObservationIgnored private var generation = 0

  public init(
    access: @escaping () -> CameraAccess, requestAccess: @escaping () async -> Bool,
    timeout: Duration = EngineControl.replyTimeout, development: Bool = false
  ) {
    self.access = access
    self.requestAccess = requestAccess
    self.timeout = timeout
    self.labels = RuntimeLabels(development: development)
  }

  /// Every session starts with sharing off.
  public func connect(_ send: @escaping Send) {
    disconnect()
    self.send = send
    setRunning(true)
  }

  /// Call before closing the engine's connection, which carries the last order.
  public func disconnect() {
    turnOff(Self.offline)
    stop = nil
    send = nil
    running = false
  }

  /// A pause turns the microphone off, and a resume restores the choice.
  public func setRunning(_ value: Bool) {
    guard send != nil else { return }
    running = value
    guard value else {
      turnOff(chosen ? Self.willResume : Self.paused, keepsChoice: true)
      return
    }
    guard chosen else {
      if !busy { message = nil }
      return
    }
    guard !orderedOn else { return }
    switch access() {
    case .authorized: turnOn()
    // Only the user's own click opens the macOS prompt.
    case .undetermined: turnOff()
    case .missingDescription: turnOff(Self.needsNewerBuild)
    case .denied: turnOff(Self.denied)
    }
  }

  public func set(_ on: Bool) {
    guard on else {
      turnOff(send == nil ? Self.offline : (running ? nil : Self.paused), always: true)
      return
    }
    guard running, send != nil else { return }
    switch access() {
    case .authorized: turnOn()
    case .missingDescription: turnOff(Self.needsNewerBuild)
    case .denied: turnOff(Self.denied)
    case .undetermined:
      generation &+= 1
      let current = generation
      busy = true
      message = "Checking microphone access…"
      Task {
        let granted = await requestAccess()
        guard generation == current else { return }
        if granted && access() == .authorized { turnOn() } else { turnOff(Self.denied) }
      }
    }
  }

  /// Permission can change in System Settings while the app is in the background.
  public func refresh() {
    if orderedOn, access() != .authorized { turnOff(Self.denied) }
  }

  private func turnOn() {
    generation &+= 1
    let current = generation
    busy = true
    stop = nil
    message = "Turning on microphone…"
    orderedOn = true
    _ = Task { [weak self, timeout] in
      try await Task.sleep(for: timeout, clock: .suspending)
      guard let self, self.generation == current, self.busy else { return }
      self.turnOff("Could not turn on the microphone. Android did not answer.")
    }
    send?(true) { [weak self] result in
      Task { @MainActor in
        guard let self, self.generation == current else { return }
        switch result {
        case .success:
          self.busy = false
          self.chosen = true
          self.message = Self.on
        case .failure(let error):
          let reason = BootFailure.connection(error, labels: self.labels)
          self.turnOff("Could not turn on the microphone. \(reason)")
        }
      }
    }
  }

  private func turnOff(_ message: String? = nil, keepsChoice: Bool = false, always: Bool = false) {
    generation &+= 1
    let current = generation
    busy = false
    if !keepsChoice { chosen = false }
    self.message = message
    guard let send, orderedOn || always else { return }
    orderedOn = false
    stop = Stop(order: current)
    let deadline = QueueDeadline(after: timeout) { [weak self] in
      Task { @MainActor in
        guard let self, self.stop?.order == current else { return }
        self.stop?.unconfirmed = true
      }
    }
    send(false) { [weak self] result in
      deadline.cancel()
      Task { @MainActor in
        guard let self, self.stop?.order == current else { return }
        switch result {
        case .success: self.stop = nil
        case .failure: self.stop?.unconfirmed = true
        }
      }
    }
  }
}
