import AppKit
import PlayerCore
import PlayerInput

/// Both offscreen and windowed runs use the same control stream and input routing.
@MainActor
final class ProbeSession {
  private var coordinator: VirtualWindowCoordinator?
  private var failure: Error?
  private var focus = VirtualWindowFocus()
  private var selected: Int64?
  private var native = false
  private var advancing = false
  private(set) var panels: [Int64: ProbePanel] = [:]
  var exercise: WindowExercise?

  func connect(runtime: URL, packages: [String], windows: Bool) async throws {
    let client = GuestClient(runtime: runtime)
    let launchers = try await client.list().apps.map {
      VirtualWindowTarget(package: $0.package, activity: $0.activity)
    }
    let targets = try VirtualWindowTarget.resolve(packages, from: launchers)
    let control = VirtualWindowCoordinator(client: client)
    native = windows
    coordinator = control
    defer {
      coordinator = nil
      for panel in panels.values { panel.remove() }
      panels.removeAll()
    }
    try await control.run { [self] event in
      do {
        switch event {
        case .control(.ready):
          for (index, target) in targets.enumerated() {
            let number = Int64(index + 1)
            let panel = ProbePanel(number: number, session: self)
            panels[number] = panel
            if native { panel.show(target.package) }
            try control.open(
              window: number, package: target.package, activity: target.activity,
              geometry: panel.desired, ime: .hide)
          }
        case .control(let message):
          try receive(message, from: control)
        case .present(let frame):
          guard let panel = panels[frame.id.window], panel.id == frame.id, !panel.closing
          else { return }
          try panel.present(frame)
          updateFocus()
          resize(panel)
        case .blank(let id):
          guard let panel = panels[id.window], panel.picture?.id == id else { return }
          panel.blank()
          updateFocus()
        case .failed(let id, let reason):
          throw ProbeError("Window \(id.window) failed (\(reason)).")
        }
        advance()
      } catch {
        fail(error)
      }
    }
    if let failure { throw failure }
    guard panels.isEmpty else { throw ProbeError("The session ended with windows still open.") }
  }

  private func receive(_ event: VirtualDeviceEvent, from control: VirtualWindowCoordinator) throws {
    switch event {
    case .pending:
      if exercise == nil { print("Waiting for confirmation in Android System.") }
    case .bind(let id, let geometry, _):
      guard let panel = panels[id.window] else { throw VirtualDeviceError.staleWindow }
      panel.id = id
      panel.geometry = geometry
      panel.resizing = false
      if panel.closing {
        try control.send(.close, to: id)
      } else {
        try control.setFocused(selected == id.window, for: id)
      }
    case .retire(let id):
      guard let panel = panels[id.window], panel.id == id else { return }
      panel.id = nil
      panel.resetInput()
      if focus.active == id { focus.active = nil }
    case .closed(let id), .stopped(let id):
      panels.removeValue(forKey: id.window)?.remove()
      if panels.isEmpty { control.disconnect() }
    case .empty(let id):
      panels[id.window]?.closing = true
    case .openRejected(let number):
      throw ProbeError("Android declined to open window \(number).")
    case .rejected(let id, let operation):
      throw ProbeError("Android rejected \(operation.rawValue) for window \(id.window).")
    case .disconnected:
      for panel in panels.values { panel.blank() }
      focus.active = nil
    case .ready, .launched, .top, .blocked: break
    }
  }

  func updateFocus() {
    if native {
      select(NSApp.isActive && !NSApp.isHidden ? panels.values.first(where: { $0.isKey }) : nil)
    } else {
      select(selected.flatMap { panels[$0] })
    }
  }

  func deactivate() { select(nil) }

  func select(_ panel: ProbePanel?) {
    guard let coordinator else { return }
    do {
      if selected != panel?.number {
        if let selected, let old = panels[selected] {
          old.resetInput()
          if let id = old.id { try coordinator.setFocused(false, for: id) }
        }
        selected = panel?.number
        if let id = panel?.id { try coordinator.setFocused(true, for: id) }
      }
      // The previous generation can still be visible until AppKit draws the new picture.
      if let panel, let id = panel.id, panel.drawn == id, coordinator.acceptsInput(for: id) {
        focus.active = id
      } else {
        focus.active = nil
      }
      advance()
    } catch { fail(error) }
  }

  func focused(_ panel: ProbePanel) -> Bool {
    panel.id != nil && focus.active == panel.id
  }

  func touch(_ action: VirtualTouchAction, at point: CGPoint, in panel: ProbePanel) {
    // A click takes over the same guest pointer. End the drag before its new down.
    if action == .down {
      scroll(.cancelled, at: point, in: panel, dx: 0, dy: 0, precise: true)
    } else if panel.scroll.isDragging {
      return
    }
    sendTouch(action, at: point, in: panel)
  }

  func scroll(
    _ phase: VirtualScroll.Phase, at point: CGPoint, in panel: ProbePanel,
    dx: CGFloat, dy: CGFloat, precise: Bool
  ) {
    // Scrolling can't select a display or interrupt a mouse drag.
    guard let id = panel.id, focus.canType(in: id), coordinator?.acceptsInput(for: id) == true,
      !panel.touching || panel.scroll.isDragging
    else { return }
    let touches = panel.scroll.handle(
      phase, at: point, in: panel.content, dx: dx, dy: dy, precise: precise)
    for touch in touches {
      switch touch {
      case .down(let at): sendTouch(.down, at: at, in: panel)
      case .move(let at): sendTouch(.move, at: at, in: panel)
      case .up(let at): sendTouch(.up, at: at, in: panel)
      case .cancel(let at): sendTouch(.cancel, at: at, in: panel)
      }
    }
  }

  private func sendTouch(_ action: VirtualTouchAction, at point: CGPoint, in panel: ProbePanel) {
    guard let coordinator, let id = panel.id, focused(panel),
      coordinator.acceptsInput(for: id), (action == .down) != panel.touching
    else { return }
    guard let pixel = panel.geometry.touchPixel(at: point, in: panel.content, for: action)
    else {
      if action == .down {
        // The click revokes typing. A later key up will no longer reach Android.
        focus.click(in: id, insideContent: false)
        panel.resetInput()
        do { try coordinator.send(.releaseInput, to: id) } catch { fail(error) }
      }
      return
    }
    do {
      try coordinator.send(.touch(action, pointer: 0, x: pixel.x, y: pixel.y), to: id)
      panel.touching = action == .down || action == .move
      if action == .down { focus.click(in: id, insideContent: true) }
    } catch { fail(error) }
  }

  func key(
    _ event: VirtualKeyPresses.Event, code: UInt16, in panel: ProbePanel,
    command: Bool = false, function: Bool = false
  ) {
    guard let coordinator, let id = panel.id, focus.canType(in: id),
      coordinator.acceptsInput(for: id)
    else { return }
    do {
      for key in panel.keys.handle(event, keyCode: code, command: command, function: function) {
        switch key {
        case .down(let code): try coordinator.send(.key(.down, keyCode: code), to: id)
        case .up(let code): try coordinator.send(.key(.up, keyCode: code), to: id)
        }
      }
    } catch { fail(error) }
  }

  func back(in panel: ProbePanel) {
    guard let coordinator, let id = panel.id, focus.canType(in: id),
      coordinator.acceptsInput(for: id)
    else { return }
    do {
      // Keep Back separate from Escape and from any modifiers held in this view.
      panel.resetInput()
      try coordinator.send(.releaseInput, to: id)
      try coordinator.send(.key(.down, keyCode: 4), to: id)
      try coordinator.send(.key(.up, keyCode: 4), to: id)
    } catch { fail(error) }
  }

  func resize(_ panel: ProbePanel) {
    guard let coordinator, let id = panel.id, panel.picture?.id == id,
      !panel.resizing, !panel.closing, panel.desired != panel.geometry
    else { return }
    do {
      try coordinator.send(.resize(panel.desired), to: id)
      panel.resizing = true
      panel.resetInput()
      if focus.active == id { focus.active = nil }
    } catch { fail(error) }
  }

  func close(_ panel: ProbePanel) {
    guard let coordinator, !panel.closing else { return }
    panel.closing = true
    panel.blank()
    if let id = panel.id {
      if focus.active == id { focus.active = nil }
      do { try coordinator.send(.close, to: id) } catch { fail(error) }
    }
  }

  private func fail(_ error: Error) {
    guard failure == nil else { return }
    failure = error
    coordinator?.disconnect()
  }

  // Let AppKit and the coordinator finish their callbacks before driving the next step.
  func advance() {
    guard let exercise, !advancing, failure == nil else { return }
    advancing = true
    Task { [weak self] in
      guard let self, coordinator != nil else { return }
      advancing = false
      do { try exercise.step(self) } catch { fail(error) }
    }
  }
}
