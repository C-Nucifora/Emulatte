import AppKit
import Combine
import PlayerCore

/// The manager owns the prompt and one service connection, even with no app windows.
@MainActor
public final class AccessibilitySession: ObservableObject {
  public enum State {
    case inactive, checking, unsupported, unavailable, asking, off, revoked, sharing
  }
  @Published public private(set) var state: State = .inactive
  public static let explanation =
    "Emulatte turns on Android’s accessibility service only while VoiceOver or Switch Control is on. When Android is unlocked, macOS can read text and use controls. This includes windows that block screenshots and private notifications in the open notification shade. Screenshots and recording stay off."

  private let record: SessionRecord
  private let consent: AccessibilityConsent
  private let showSettings: @MainActor () -> NSWindow?
  private var prompt: NSAlert?
  private var published = false
  private lazy var stream = AccessibilityStream(
    reset: { [weak self] in self?.reset() },
    retry: { [weak self] in self?.reset(retrying: true) },
    run: { [weak self] in try await self?.connect() })

  public init(
    record: SessionRecord, managedInstance: UUID?,
    showSettings: @escaping @MainActor () -> NSWindow?
  ) {
    self.record = record
    self.showSettings = showSettings
    consent = AccessibilityConsent(managedInstance: managedInstance)
    stream.observeWorkspace()
  }

  public func setPaused(_ paused: Bool) { stream.setPaused(paused) }
  public func stop() { stream.stop() }

  public var canTurnOff: Bool { consent.canTurnOff }

  /// Only the attached guest needs to identify itself when opening inactive Settings.
  public func inspectPermission() async {
    guard stream.idle, !AccessibilityStream.needed, !Task.isCancelled else { return }
    do {
      let updated = try await consent.inspectAttachedPermission {
        try await record.guest.accessibilityStatus()
      }
      if updated, stream.idle, !Task.isCancelled { state = .inactive }
    } catch {
      if stream.idle, !Task.isCancelled { state = Self.failureState(error) }
    }
  }

  static func failureState(_ error: any Error) -> State {
    if case GuestAccessibilityError.unsupported = error { return .unsupported }
    return .unavailable
  }

  public func requestPermission() {
    guard stream.active, AccessibilityStream.needed, state == .off || state == .revoked else {
      return
    }
    stream.restart()
    consent.requestPermission()
  }

  public func turnOff() {
    consent.turnOff()
    stream.restart()
  }

  private func reset(retrying: Bool = false) {
    if published {
      published = false
      try? record.publishAccessibilityGrant(nil)
    }
    consent.invalidate(retrying: retrying)
    if let alert = prompt {
      prompt = nil
      alert.window.sheetParent?.endSheet(alert.window)
    }
    if !stream.active {
      state = .inactive
    } else if state == .sharing || state == .asking {
      state = .checking
    }
  }

  private func connect() async throws {
    guard !Task.isCancelled, AccessibilityStream.needed else { throw CancellationError() }
    let attempt = consent.begin()
    state = .checking
    do {
      let status = try await record.guest.accessibilityStatus()
      guard !Task.isCancelled, AccessibilityStream.needed,
        let decision = consent.check(status, attempt: attempt)
      else { throw CancellationError() }
      if decision == .ask {
        state = .asking
        let answer = await ask()
        guard !Task.isCancelled, AccessibilityStream.needed else { throw CancellationError() }
        consent.answer(answer, attempt: attempt)
      }
      guard consent.decision == .allowed else {
        state = consent.decision == .revoked ? .revoked : .off
        throw AccessibilityStream.Finished()
      }
      state = .checking
      try await record.guest.accessibilitySession(revision: status.revision, grant: attempt) {
        [weak self] in
        try await self?.ready(attempt)
      }
    } catch GuestAccessibilityError.revoked {
      guard !Task.isCancelled else { return }
      consent.revoked(attempt: attempt)
      state = .revoked
      throw AccessibilityStream.Finished()
    } catch let error as GuestAccessibilityError {
      if error == .busy || error == .unavailable { throw error }
      if !Task.isCancelled { state = Self.failureState(error) }
      throw AccessibilityStream.Finished()
    } catch GuestError.invalidReply, GuestError.rejected {
      if !Task.isCancelled { state = .unavailable }
      throw AccessibilityStream.Finished()
    }
  }

  private func ready(_ attempt: UUID) throws {
    guard !Task.isCancelled, AccessibilityStream.needed, consent.ready(attempt: attempt) else {
      throw CancellationError()
    }
    try record.publishAccessibilityGrant(attempt)
    published = true
    state = .sharing
  }

  private func ask() async -> Bool {
    guard let window = showSettings(), stream.active, !Task.isCancelled else { return false }
    let alert = NSAlert()
    alert.messageText = "Share this Android instance’s text and controls with macOS?"
    alert.informativeText =
      Self.explanation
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

  static var needed: Bool {
    NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled
  }

  var active: Bool { !stopped && enabled && !paused }
  var idle: Bool { !stopped && !enabled && !paused }

  private let run: @MainActor () async throws -> Void
  private let reset: @MainActor () -> Void
  private let retry: @MainActor () -> Void
  private var observations: [NSKeyValueObservation] = []
  private var task: Task<Void, Never>?
  private var enabled = false
  private var paused = false
  private var stopped = false

  init(
    reset: @escaping @MainActor () -> Void = {},
    retry: (@MainActor () -> Void)? = nil,
    run: @escaping @MainActor () async throws -> Void
  ) {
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

  private func refresh() {
    let workspace = NSWorkspace.shared
    update(voiceOver: workspace.isVoiceOverEnabled, switchControl: workspace.isSwitchControlEnabled)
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

  func restart() {
    task?.cancel()
    task = nil
    reset()
    reconcile()
  }

  private func reconcile() {
    guard active else {
      task?.cancel()
      task = nil
      reset()
      return
    }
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
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
  }
}
