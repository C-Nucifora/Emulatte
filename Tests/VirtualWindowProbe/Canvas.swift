import AppKit
import IOKit.hidsystem
import PlayerCore
import PlayerInput

final class Canvas: NSView {
  weak var panel: ProbePanel?
  private var functionDown = false

  func resetModifiers() { functionDown = false }

  override var acceptsFirstResponder: Bool { true }
  override var isOpaque: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    panel?.draw(in: context, bounds: bounds)
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    panel?.session.updateFocus()
    touch(.down, event)
  }

  override func mouseDragged(with event: NSEvent) { touch(.move, event) }
  override func mouseUp(with event: NSEvent) { touch(.up, event) }

  override func rightMouseDown(with event: NSEvent) {
    guard let panel, panel.content.contains(convert(event.locationInWindow, from: nil)) else {
      return
    }
    panel.session.back(in: panel)
  }

  @objc func androidBack(_ sender: Any?) {
    guard let panel else { return }
    panel.session.back(in: panel)
  }

  override func scrollWheel(with event: NSEvent) {
    guard let panel else { return }
    let phase: VirtualScroll.Phase
    if !event.momentumPhase.isEmpty {
      phase = .momentum
    } else if event.phase.isEmpty {
      phase = .discrete
    } else if event.phase.contains(.cancelled) {
      phase = .cancelled
    } else if event.phase.contains(.ended) {
      phase = .ended
    } else if event.phase.contains(.began) {
      phase = .began
    } else if event.phase.contains(.changed) {
      phase = .changed
    } else {
      return
    }
    panel.session.scroll(
      phase, at: convert(event.locationInWindow, from: nil), in: panel,
      dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas
    )
  }

  private func touch(_ action: VirtualTouchAction, _ event: NSEvent) {
    guard let panel else { return }
    panel.session.touch(action, at: convert(event.locationInWindow, from: nil), in: panel)
  }

  override func keyDown(with event: NSEvent) {
    key(.keyDown(isRepeat: event.isARepeat), event)
    if event.modifierFlags.contains(.command)
      || (functionDown && !VirtualKeyboard.navigationRemap(event.keyCode))
    {
      super.keyDown(with: event)
    }
  }

  override func keyUp(with event: NSEvent) { key(.keyUp, event) }

  override func flagsChanged(with event: NSEvent) {
    let flags = event.modifierFlags
    // Navigation keys set .function too. Only an actual Fn transition starts a shortcut.
    if event.keyCode == 0x3F { functionDown = flags.contains(.function) }
    func down(_ own: Int32, _ other: Int32, _ flag: NSEvent.ModifierFlags) -> Bool {
      if flags.rawValue & UInt(own | other) != 0 { return flags.rawValue & UInt(own) != 0 }
      return flags.contains(flag)
    }
    let pressed =
      switch event.keyCode {
      case 0x38: down(NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK, .shift)
      case 0x3C: down(NX_DEVICERSHIFTKEYMASK, NX_DEVICELSHIFTKEYMASK, .shift)
      case 0x3A: down(NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK, .option)
      case 0x3D: down(NX_DEVICERALTKEYMASK, NX_DEVICELALTKEYMASK, .option)
      case 0x3B: down(NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK, .control)
      case 0x3E: down(NX_DEVICERCTLKEYMASK, NX_DEVICELCTLKEYMASK, .control)
      case 0x39: flags.contains(.capsLock)
      default: false
      }
    key(.flagsChanged(isDown: pressed), event)
  }

  private func key(_ action: VirtualKeyPresses.Event, _ event: NSEvent) {
    guard let panel else { return }
    if !event.modifierFlags.contains(.function) { functionDown = false }
    panel.session.key(
      action, code: event.keyCode, in: panel, command: event.modifierFlags.contains(.command),
      function: functionDown)
  }
}
