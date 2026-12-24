import AppKit
import PlayerCore

/// The manager retains one session for its active guest, even when no
/// launcher or Android System window is open.
@MainActor
public final class AccessibilitySession {
  private let stream: AccessibilityStream

  public init(guest: GuestClient) {
    stream = AccessibilityStream { try await guest.accessibilitySession() }
    stream.observeWorkspace()
  }

  public func setPaused(_ paused: Bool) { stream.setPaused(paused) }
  public func stop() { stream.stop() }
}

/// Both processes observe the same Mac settings. Only the manager's stream
/// enables the Android service. A watch can race that connection at startup.
@MainActor
final class AccessibilityStream {
  private let run: @MainActor () async throws -> Void
  private let reset: @MainActor () -> Void
  private var observations: [NSKeyValueObservation] = []
  private var task: Task<Void, Never>?
  private var enabled = false
  private var paused = false
  private var stopped = false

  init(
    reset: @escaping @MainActor () -> Void = {},
    run: @escaping @MainActor () async throws -> Void
  ) {
    self.reset = reset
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

  private func reconcile() {
    guard !stopped, enabled, !paused else {
      task?.cancel()
      task = nil
      reset()
      return
    }
    guard task == nil else { return }
    task = Task { [run, reset] in
      while !Task.isCancelled {
        do {
          // A clean return means Android sent disconnected. Reopen the session
          // or watch just as we would after losing its socket.
          try await run()
        } catch GuestAccessibilityError.unsupported, GuestAccessibilityError.rejected,
          GuestError.invalidReply
        {
          if !Task.isCancelled { reset() }
          return
        } catch {
          // Android may be starting, or the manager may still be connecting.
        }
        guard !Task.isCancelled else { return }
        reset()
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
  }
}
