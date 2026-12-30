import Foundation
import Lifecycle

extension AndroidLifecycle.Phase {
  var label: String {
    switch self {
    case .stopped: "Offline"
    case .starting: "Starting Android"
    case .waitingForAndroid: "Waiting for Android"
    case .running: "Running"
    case .paused: "Paused"
    case .stopping: "Stopping"
    }
  }
}

@MainActor
final class BackgroundActivity {
  static let keepReadyKey = "keepAndroidReady"
  var keepReady = UserDefaults.standard.bool(forKey: BackgroundActivity.keepReadyKey) {
    didSet { UserDefaults.standard.set(keepReady, forKey: Self.keepReadyKey) }
  }

  private var policy = AndroidLifecycle()
  private var timer: Task<Void, Never>?

  func reset(keepingLastAppClose: Bool = false) {
    timer?.cancel()
    timer = nil
    policy.reset(keepingLastAppClose: keepingLastAppClose)
  }

  func handle(
    _ event: AndroidLifecycle.Event, session: RuntimeManager, excluding pid: pid_t? = nil
  ) {
    let state = session.backgroundState(excluding: pid)
    switch policy.handle(event, in: state) {
    case .none: break
    case .start:
      guard event != .prepare || session.canPrepareInBackground else { return }
      session.start(mayAsk: event == .openApp)
    case .pause, .resume: session.togglePause()
    case .stop: session.requestStop()
    case .cancelPause:
      timer?.cancel()
      timer = nil
    case .schedulePause:
      timer = Task { [weak self, weak session] in
        do { try await Task.sleep(for: AndroidLifecycle.idleGrace) } catch { return }
        guard let self, let session, !Task.isCancelled else { return }
        timer = nil
        handle(.graceElapsed, session: session)
      }
    }
  }
}
