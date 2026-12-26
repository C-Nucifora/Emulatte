import AppKit
import Combine
import PlayerCore

/// The manager owns the prompt and one service connection, even with no app windows.
@MainActor
public final class AccessibilitySession: ObservableObject {
  public enum State {
    case inactive, paused, checking, unsupported, unavailable, failed, asking, off, revoked, sharing
  }
  @Published public private(set) var state: State = .inactive
  public static let explanation =
    "Emulatte turns on Android’s accessibility service only while VoiceOver or Switch Control is on. When Android is unlocked, macOS can read text and use controls. This includes windows that block screenshots and private notifications in the open notification shade. Screenshots and recording stay off."

  private let consent: AccessibilityConsent
  private let features: AccessibilityStream.Features
  private var needed: Bool { stream.isNeeded }
  private let read: @MainActor () async throws -> GuestAccessibilityStatus
  typealias Connect = @MainActor (
    UUID, UUID, @escaping @Sendable () async throws -> Void
  ) async throws -> Void
  private let open: Connect
  private let publish: @MainActor (UUID?) throws -> Void
  private let ask: @MainActor (UUID) async -> Bool
  private let dismiss: @MainActor () -> Void
  private var published = false
  private var failures = 0
  private(set) lazy var stream = AccessibilityStream(
    features: features,
    reset: { [weak self] in self?.reset() },
    retry: { [weak self] in self?.reset(retrying: true) },
    run: { [weak self] in try await self?.connect() })

  public convenience init(
    record: SessionRecord, managedInstance: UUID?,
    showSettings: @escaping @MainActor () -> NSWindow?
  ) {
    let prompt = PermissionPrompt(
      folder: managedInstance.map { InstanceSelection(id: $0).folder }, showSettings: showSettings)
    self.init(
      consent: AccessibilityConsent(managedInstance: managedInstance),
      features: { AccessibilityStream.workspaceFeatures },
      read: { try await record.guest.accessibilityStatus() },
      open: { revision, grant, ready in
        try await record.guest.accessibilitySession(revision: revision, grant: grant, onReady: ready)
      },
      publish: { try record.publishAccessibilityGrant($0) },
      ask: prompt.ask, dismiss: prompt.dismiss)
    stream.observeWorkspace()
  }

  init(
    consent: AccessibilityConsent, features: @escaping AccessibilityStream.Features,
    read: @escaping @MainActor () async throws -> GuestAccessibilityStatus,
    open: @escaping Connect, publish: @escaping @MainActor (UUID?) throws -> Void,
    ask: @escaping @MainActor (UUID) async -> Bool, dismiss: @escaping @MainActor () -> Void
  ) {
    self.consent = consent
    self.features = features
    self.read = read
    self.open = open
    self.publish = publish
    self.ask = ask
    self.dismiss = dismiss
  }

  public func setPaused(_ paused: Bool) { stream.setPaused(paused) }
  public func stop() { stream.stop() }

  public var canTurnOff: Bool { consent.canTurnOff }

  public var canRequest: Bool {
    stream.active && needed && (state == .off || state == .revoked)
  }

  private var idleState: State {
    switch consent.decision {
    case .revoked: .revoked
    case .denied: .off
    default: .inactive
    }
  }

  public func inspectPermission() async {
    while stream.idle, !needed, !Task.isCancelled, state != .off {
      do {
        let updated = try await consent.inspectPermission(read: read)
        if updated, stream.idle, !Task.isCancelled { state = idleState }
        return
      } catch {
        guard stream.idle, !Task.isCancelled else { return }
        state = Self.failureState(error)
        guard state == .unavailable else { return }
        do { try await Task.sleep(for: AccessibilityStream.retryDelay) } catch { return }
      }
    }
  }

  static func failureState(_ error: any Error) -> State {
    switch error {
    case GuestAccessibilityError.unsupported: .unsupported
    case GuestError.invalidReply, GuestError.rejected, GuestAccessibilityError.rejected,
      GuestAccessibilityError.refused: .failed
    default: .unavailable
    }
  }

  public func requestPermission() {
    guard canRequest else { return }
    stream.restart()
    consent.requestPermission()
  }

  public func turnOff() {
    consent.turnOff()
    stream.cancel()
    if stream.active { state = .off }
  }

  private func reset(retrying: Bool = false) {
    if published {
      published = false
      try? publish(nil)
    }
    consent.invalidate(retrying: retrying)
    dismiss()
    // A busy service or a broken socket can outlast startup. Keep retrying
    // at the same interval, but stop showing "Checking" after three failures.
    if retrying && state != .sharing {
      failures += 1
    } else {
      failures = 0
    }
    if stream.paused {
      state = .paused
    } else if !stream.active {
      state = idleState
    } else if failures >= 3 {
      state = .unavailable
    } else if state == .sharing || state == .asking {
      state = .checking
    }
  }

  private func connect() async throws {
    guard !Task.isCancelled, needed else { throw CancellationError() }
    let attempt = consent.begin()
    if state != .unavailable { state = .checking }
    do {
      let status = try await read()
      guard !Task.isCancelled, needed,
        let decision = consent.check(status, attempt: attempt)
      else { throw CancellationError() }
      if decision == .ask {
        state = .asking
        let answer = await ask(status.instance)
        guard !Task.isCancelled, needed else { throw CancellationError() }
        consent.answer(answer, attempt: attempt)
      }
      guard consent.decision == .allowed else {
        state = consent.decision == .revoked ? .revoked : .off
        throw AccessibilityStream.Finished()
      }
      if state != .unavailable { state = .checking }
      try await open(status.revision, attempt) { [weak self] in
        try await self?.ready(attempt)
      }
    } catch GuestAccessibilityError.revoked {
      guard !Task.isCancelled else { return }
      consent.revoked(attempt: attempt)
      state = .revoked
      throw AccessibilityStream.Finished()
    } catch let error as GuestAccessibilityError {
      if error == .busy { throw error }
      if error == .unavailable {
        if !Task.isCancelled { state = .unavailable }
        throw error
      }
      if !Task.isCancelled { state = error == .unsupported ? .unsupported : .failed }
      throw AccessibilityStream.Finished()
    } catch GuestError.invalidReply, GuestError.rejected {
      if !Task.isCancelled { state = .failed }
      throw AccessibilityStream.Finished()
    }
  }

  private func ready(_ attempt: UUID) throws {
    guard !Task.isCancelled, needed, consent.ready(attempt: attempt) else {
      throw CancellationError()
    }
    try publish(attempt)
    failures = 0
    published = true
    state = .sharing
  }
}

@MainActor
private final class PermissionPrompt {
  private let folder: URL?
  private let showSettings: @MainActor () -> NSWindow?
  private var prompt: NSAlert?

  init(folder: URL?, showSettings: @escaping @MainActor () -> NSWindow?) {
    self.folder = folder
    self.showSettings = showSettings
  }

  func dismiss() {
    guard let alert = prompt else { return }
    prompt = nil
    alert.window.sheetParent?.endSheet(alert.window)
  }

  func ask(guest: UUID) async -> Bool {
    guard let window = showSettings(), !Task.isCancelled else { return false }
    let alert = NSAlert()
    alert.messageText = InstanceText.accessibilityQuestion(folder: folder, guest: guest)
    alert.informativeText =
      AccessibilitySession.explanation
      + " In Emulatte, open Android Runtime and look under Android accessibility to change this."
    alert.addButton(withTitle: "Don’t Allow").keyEquivalent = "\u{1b}"
    alert.addButton(withTitle: "Allow")
    prompt = alert
    let response = await alert.beginSheetModal(for: window)
    guard prompt === alert else { return false }
    prompt = nil
    return response == .alertSecondButtonReturn
  }
}

/// Both processes observe the same Mac settings. Only the manager's stream
/// enables the Android service. Each launcher also needs its current grant.
@MainActor
final class AccessibilityStream {
  struct Finished: Error {}
  /// Waits for the guest service to come back. The second is a guess.
  static let retryDelay = Duration.seconds(1)

  typealias Features = @MainActor () -> (voiceOver: Bool, switchControl: Bool)

  static var workspaceFeatures: (voiceOver: Bool, switchControl: Bool) {
    (NSWorkspace.shared.isVoiceOverEnabled, NSWorkspace.shared.isSwitchControlEnabled)
  }

  static var needed: Bool {
    let current = workspaceFeatures
    return current.voiceOver || current.switchControl
  }

  var isNeeded: Bool {
    let current = features()
    return current.voiceOver || current.switchControl
  }

  var active: Bool { !stopped && enabled && !paused }
  var idle: Bool { !stopped && !enabled && !paused }

  private let features: Features
  private let run: @MainActor () async throws -> Void
  private let reset: @MainActor () -> Void
  private let retry: @MainActor () -> Void
  private var observations: [NSKeyValueObservation] = []
  private var task: Task<Void, Never>?
  private var enabled = false
  private(set) var paused = false
  private var stopped = false

  init(
    features: @escaping Features = { AccessibilityStream.workspaceFeatures },
    reset: @escaping @MainActor () -> Void = {},
    retry: (@MainActor () -> Void)? = nil,
    run: @escaping @MainActor () async throws -> Void
  ) {
    self.features = features
    self.reset = reset
    self.retry = retry ?? reset
    self.run = run
  }

  deinit { task?.cancel() }

  func observeWorkspace() {
    let workspace = NSWorkspace.shared
    observations = [
      workspace.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
        Task { @MainActor in self?.refresh() }
      },
      workspace.observe(\.isSwitchControlEnabled) { [weak self] _, _ in
        Task { @MainActor in self?.refresh() }
      },
    ]
    refresh()
  }

  func refresh() {
    let current = features()
    update(voiceOver: current.voiceOver, switchControl: current.switchControl)
  }

  func update(voiceOver: Bool, switchControl: Bool) {
    enabled = voiceOver || switchControl
    reconcile()
  }

  func setPaused(_ paused: Bool) {
    self.paused = paused
    reconcile()
  }

  func stop() {
    observations = []
    stopped = true
    reconcile()
  }

  func cancel() {
    task?.cancel()
    task = nil
    reset()
  }

  func restart() {
    cancel()
    reconcile()
  }

  private func reconcile() {
    guard active else { return cancel() }
    guard task == nil else { return }
    task = Task { [run, reset, retry] in
      while !Task.isCancelled {
        do {
          // A clean return means Android sent disconnected. Reopen the session
          // or watch just as we would after losing its socket.
          try await run()
        } catch is Finished, is CancellationError, GuestAccessibilityError.revoked,
          GuestAccessibilityError.unsupported, GuestAccessibilityError.rejected, GuestError
            .invalidReply
        {
          if !Task.isCancelled { reset() }
          return
        } catch {
          // Android may be starting, or the manager may still be connecting.
        }
        guard !Task.isCancelled else { return }
        retry()
        do { try await Task.sleep(for: Self.retryDelay) } catch { return }
      }
    }
  }
}
