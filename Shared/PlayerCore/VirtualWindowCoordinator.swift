import Foundation

/// One lab VDM session. Open explicitly after ready, using the activity returned by list.
/// Only present pictures delivered here. A launch reply alone says nothing about placement.
@MainActor
public final class VirtualWindowCoordinator {
  public enum Event: Sendable {
    case control(VirtualDeviceEvent)
    case present(VirtualWindowFrame)
    /// Clear the last presented copy. During resize it can belong to a retired generation.
    case blank(VirtualWindowID)
    case failed(VirtualWindowID, Failure)
  }

  public enum Failure: Equatable, Sendable {
    case blocked
    case command(VirtualDeviceError)
    case frame(VirtualWindowFrameError)
    case transport
  }

  private final class Window {
    enum Launch { case waiting, sent, accepted, failed }
    enum Top: Equatable {
      case unknown, unexpected, app
      case helper(String, String)

      var allowed: Bool { self != .unknown && self != .unexpected }
    }
    enum Phase {
      case opening
      case active(VirtualWindowID)
      case retired
    }

    let package: String
    let activity: String
    var launch = Launch.waiting
    // Before the first top event, pixels may arrive on the other socket. A known
    // mismatch discards them until Android reports the target package again.
    var top = Top.unknown
    var hasPresentedApp = false
    var focused = true
    var resizing = false
    var closing = false
    var requestedRedraw = false

    var phase = Phase.opening
    var id: VirtualWindowID? {
      if case .active(let id) = phase { return id }
      return nil
    }
    var geometry: VirtualWindowGeometry
    var owner: VirtualWindowFrames?
    var ready = false
    var attachIfCloseRejected = false
    var unbindPending = false
    var candidate: VirtualWindowFrame?
    var displayed: VirtualWindowID?

    init(package: String, activity: String, geometry: VirtualWindowGeometry) {
      self.package = package
      self.activity = activity
      self.geometry = geometry
    }

    func classify(package: String, activity: String) -> Top {
      if package == self.package { return .app }
      // Android can open another dialog before the app redraws between them.
      guard hasPresentedApp else { return .unexpected }
      // Android 17 lab components only. Their packages also contain unrelated activities.
      switch (package, activity) {
      case ("android", "com.android.internal.app.ResolverActivity"),
        ("com.android.intentresolver", "com.android.intentresolver.ChooserActivity"),
        ("com.android.intentresolver", "com.android.intentresolver.ChooserActivityLauncher"),
        ("com.android.documentsui", "com.android.documentsui.picker.PickActivity"),
        (
          "com.android.permissioncontroller",
          "com.android.permissioncontroller.permission.ui.GrantPermissionsActivity"
        ):
        return .helper(package, activity)
      default: return .unexpected
      }
    }
  }

  private let control: VirtualDeviceControl
  private let path: String
  private let makeSocket: (VirtualWindowID) throws -> any VirtualFrameSocket
  private var windows: [Int64: Window] = [:]
  // Keep retired readers until they have released any accepted payload on their own socket.
  private var readers: [VirtualWindowID: Task<Void, Never>] = [:]
  private var notify: ((Event) -> Void)?
  private var paused = false

  init(
    control: VirtualDeviceControl, path: String,
    makeSocket: @escaping (VirtualWindowID) throws -> any VirtualFrameSocket
  ) {
    self.control = control
    self.path = path
    self.makeSocket = makeSocket
  }

  #if os(macOS)
    public convenience init(client: GuestClient) {
      self.init(control: client.virtualDeviceControl(), path: client.labSocketPath) { _ in
        GuestSocket()
      }
    }
  #endif

  /// Cancelling this task also interrupts readers draining earlier generations.
  public func run(_ receive: @escaping @MainActor (Event) -> Void) async throws {
    guard notify == nil else { throw VirtualDeviceError.busy }
    notify = receive
    defer { notify = nil }
    do {
      try await control.run { handle($0) }
    } catch {
      await finish()
      throw error
    }
    await finish()
  }

  public func disconnect() {
    control.disconnect()
    stopReaders()
  }

  private func stopReaders() {
    for task in readers.values { task.cancel() }
    let live = windows.values
    windows.removeAll()
    for window in live { blank(window) }
  }

  private func finish() async {
    stopReaders()
    for task in readers.values { await task.value }
  }

  public func open(
    window: Int64, package: String, activity: String, geometry: VirtualWindowGeometry,
    ime: VirtualIMEPolicy
  ) throws {
    guard !activity.isEmpty else { throw VirtualDeviceError.invalidArgument }
    try control.open(window: window, package: package, geometry: geometry, ime: ime)
    let next = Window(package: package, activity: activity, geometry: geometry)
    // A stopped display can be reopened from retire while a resize is outstanding.
    if let previous = windows.updateValue(next, forKey: window) { blank(previous) }
  }

  public func acceptsInput(for id: VirtualWindowID) -> Bool {
    guard let window = current(id) else { return false }
    return window.ready && window.displayed == id && window.focused && !paused
      && !window.resizing && !window.closing
  }

  public func setFocused(_ focused: Bool, for id: VirtualWindowID) throws {
    guard let window = current(id) else { throw VirtualDeviceError.staleWindow }
    window.focused = focused
    if !focused { try release(window, id) }
  }

  /// Release input before pausing the VM. Readers keep their sockets and generation.
  public func setPaused(_ paused: Bool) throws {
    self.paused = paused
    if paused {
      for window in windows.values {
        if let id = window.id { try release(window, id) }
      }
    }
  }

  private func release(_ window: Window, _ id: VirtualWindowID) throws {
    guard !window.resizing, !window.closing else { return }
    do {
      // Held input survives resize and can be released before the new reader is ready.
      try control.send(.releaseInput, to: id)
    } catch VirtualDeviceError.notBound where !window.ready {
      // A close during resize skipped this generation's bind. Only close can be retried.
    }
  }

  /// The coordinator owns binding and launch. Callers must address the generation they saw.
  public func send(_ command: VirtualWindowCommand, to id: VirtualWindowID) throws {
    guard let window = current(id) else { throw VirtualDeviceError.staleWindow }
    switch command {
    case .bound, .unbound, .launch:
      throw VirtualDeviceError.invalidArgument
    case .key, .touch, .ime:
      guard acceptsInput(for: id) else { throw VirtualDeviceError.notBound }
      try control.send(command, to: id)
    case .releaseInput:
      try release(window, id)
    case .resize:
      // VirtualDeviceSession queues releases and resize together in wire order.
      try control.send(command, to: id)
      window.resizing = true
      window.requestedRedraw = false
    case .close:
      try release(window, id)
      try control.send(.close, to: id)
      window.closing = true
      if let displayed = window.displayed, window.resizing || displayed != id { blank(window) }
    }
  }

  private func current(_ id: VirtualWindowID) -> Window? {
    guard let window = windows[id.window], window.id == id else { return nil }
    return window
  }

  private func handle(_ event: VirtualDeviceEvent) {
    var updated: Window?
    defer {
      notify?(.control(event))
      if let updated { present(updated) }
    }
    switch event {
    case .pending, .ready: break
    case .openRejected(let number):
      windows.removeValue(forKey: number)
    case .bind(let id, let geometry, _):
      guard let window = windows[id.window] else { return }
      window.phase = .active(id)
      window.geometry = geometry
      window.resizing = false
      attach(window, id)
    case .launched(let id):
      guard let window = current(id), window.launch == .sent else { return }
      window.launch = .accepted
      updated = window
    case .top(let id, let package, let activity):
      guard let window = current(id), window.launch != .waiting else { return }
      let previous = window.top
      window.top = window.classify(package: package, activity: activity)
      if !window.top.allowed || (previous != .unknown && previous != window.top) {
        // Release held input and discard both queued and visible pixels before switching.
        losePlacement(window, id)
      }
      if window.top.allowed { updated = window }
    case .blocked(let id, let package, _):
      guard let window = current(id), package == window.package else { return }
      window.launch = .failed
      window.top = .unexpected
      losePlacement(window, id)
      notify?(.failed(id, .blocked))
    case .empty(let id):
      // The session has already issued close, possibly behind a resize.
      guard let window = current(id) else { return }
      window.closing = true
      window.top = .unexpected
      blank(window)
    case .rejected(let id, let operation):
      guard let window = windows[id.window] else { return }
      switch operation {
      case .launch:
        window.launch = .failed
        window.top = .unexpected
        losePlacement(window, id)
      case .resize, .close:
        if operation == .close {
          // Close during resize skips bind. Its rejection names the replacement to close.
          window.phase = .active(id)
          window.closing = false
          if window.unbindPending { unbind(window, id) }
          if window.attachIfCloseRejected {
            window.attachIfCloseRejected = false
            attach(window, id)
          }
        }
        window.resizing = false
        if let displayed = window.displayed, !window.ready || displayed != id { blank(window) }
        bindIfReady(window, id)
        updated = window
      case .key, .touch, .ime, .dismiss: break
      }
    case .retire(let id):
      guard let window = current(id) else { return }
      window.phase = .retired
      window.owner?.retire()
      window.owner = nil
      window.ready = false
      window.unbindPending = false
      // Only the copy already on screen survives an ordinary resize. A queued
      // frame from the old reader must never become the replacement's first frame.
      window.candidate = nil
      if !window.resizing || window.closing { blank(window) }
    case .closed(let id), .stopped(let id):
      // The session frees the number before delivering retire. Its callback can
      // already have opened a new window, whose bind is still pending.
      guard let window = windows[id.window] else { return }
      switch window.phase {
      case .opening: return
      case .active(let active) where active != id: return
      case .active, .retired: break
      }
      windows.removeValue(forKey: id.window)
      blank(window)
    case .disconnected:
      stopReaders()
    }
  }

  private func attach(_ window: Window, _ id: VirtualWindowID) {
    let geometry = window.geometry
    readers[id] = Task {
      defer { readers[id] = nil }
      do {
        try Task.checkCancellation()
        guard current(id) === window else { return }
        // The Mac can close while open is pending. Its bind callback sends close
        // before this task runs, so Android may already have removed the display.
        guard !window.closing else {
          window.attachIfCloseRejected = true
          return
        }
        let owner = try VirtualWindowFrames(id: id, width: geometry.width, height: geometry.height)
        window.owner = owner
        try await owner.run(
          socket: makeSocket(id), path: path,
          onReady: { self.ready(id) }, onFrame: { self.picture($0) })
      } catch {
        guard !Task.isCancelled else { return }
        let failure = error as? VirtualWindowFrameError
        // Close can also overtake an in-flight handshake. A refused attachment has
        // no payload to drain. Keep reporting partial reads and failed releases.
        if failure == .refused, window.closing, !window.ready {
          if window.id == id {
            window.owner = nil
            window.attachIfCloseRejected = true
          }
          return
        }
        if current(id) != nil {
          ended(window, id, failure)
        } else if failure != .ended {
          // Even after retirement, a partial payload or failed release is a real error.
          if window.displayed == id { blank(window) }
          notify?(.failed(id, failure.map(Failure.frame) ?? .transport))
        }
      }
    }
  }

  private func ready(_ id: VirtualWindowID) {
    guard let window = current(id) else { return }
    window.ready = true
    bindIfReady(window, id)
  }

  private func bindIfReady(_ window: Window, _ id: VirtualWindowID) {
    guard window.ready, !window.resizing, !window.closing else { return }
    do {
      try control.send(.bound, to: id)
      guard window.launch == .waiting else { return }
      try control.send(.launch(activity: window.activity), to: id)
      window.launch = .sent
    } catch {
      window.launch = .failed
      blank(window)
      notify?(.failed(id, .command(error as? VirtualDeviceError ?? .disconnected)))
    }
  }

  private func unbind(_ window: Window, _ id: VirtualWindowID) {
    // While close is pending the session accepts no other commands. Only a
    // rejection can leave this generation alive and in need of an unbind.
    window.unbindPending = window.closing
    guard !window.closing else { return }
    do {
      try control.send(.unbound, to: id)
    } catch {
      notify?(.failed(id, .command(error as? VirtualDeviceError ?? .disconnected)))
    }
  }

  private func ended(_ window: Window, _ id: VirtualWindowID, _ failure: VirtualWindowFrameError?) {
    window.owner = nil
    window.ready = false
    // Release held input before a blank callback can close the display.
    unbind(window, id)
    // Android may end the old frame stream before acknowledging the resize.
    if failure == .ended && window.resizing && !window.closing {
      window.candidate = nil
      return
    }
    blank(window)
    guard current(id) === window else { return }
    do {
      if failure == .ended {
        guard !window.resizing, !window.closing else { return }
        // A static app may never draw on reattach. Request one new reader per explicit
        // open or resize, even if the replacement itself immediately loses its stream.
        if !window.requestedRedraw && window.launch != .failed {
          try control.send(.resize(window.geometry), to: id)
          window.resizing = true
          window.requestedRedraw = true
          return
        }
      }
      notify?(.failed(id, failure.map(Failure.frame) ?? .transport))
    } catch {
      notify?(.failed(id, .command(error as? VirtualDeviceError ?? .disconnected)))
    }
  }

  private func picture(_ frame: VirtualWindowFrame) {
    guard let window = current(frame.id), window.ready, window.top != .unexpected,
      window.launch == .sent || window.launch == .accepted
    else { return }
    // Like Gate 2, require more than one colour on the tightly packed startup image.
    // Once placed, solid-colour app content is a valid update.
    if window.displayed == nil {
      let varied = frame.bgra.withUnsafeBytes { pixels in
        memcmp(pixels.baseAddress!, pixels.baseAddress! + 4, pixels.count - 4) != 0
      }
      guard varied else {
        window.candidate = nil
        return
      }
    }
    // Hold the newest picture during resize or close. Only a rejection can show it.
    window.candidate = frame
    present(window)
  }

  private func present(_ window: Window) {
    guard window.launch == .accepted, window.top.allowed, !window.resizing, !window.closing,
      let frame = window.candidate, frame.id == window.id
    else { return }
    window.candidate = nil
    window.displayed = frame.id
    if window.top == .app { window.hasPresentedApp = true }
    notify?(.present(frame))
  }

  private func losePlacement(_ window: Window, _ id: VirtualWindowID) {
    if !window.top.allowed { window.hasPresentedApp = false }
    window.owner?.discardPendingFrames()
    do {
      try release(window, id)
    } catch {
      notify?(.failed(id, .command(error as? VirtualDeviceError ?? .disconnected)))
    }
    blank(window)
  }

  private func blank(_ window: Window) {
    window.candidate = nil
    guard let id = window.displayed else { return }
    window.displayed = nil
    notify?(.blank(id))
  }
}
