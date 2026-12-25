import AppKit
import PlayerCore

/// Simulated runs advance on guest events, focus changes and draws. Never send a global event.
@MainActor
final class WindowExercise {
  private enum Phase { case opening, first, second, resizing, resized, returning, closing, done }
  private var phase = Phase.opening
  private var first: VirtualWindowID?
  private var second: VirtualWindowID?
  private var replacement: VirtualWindowID?
  private var expected: [Input] = []
  private var previous = ""
  private var requestedActivation = false

  static func report(_ status: String) {
    FileHandle.standardError.write(Data("VirtualWindowProbe \(status)\n".utf8))
  }

  private func logState(_ session: ProbeSession) {
    let state = session.panels.keys.sorted().compactMap { number -> String? in
      guard let panel = session.panels[number], let window = panel.window else { return nil }
      let id = panel.id?.generation ?? 0
      let picture = panel.picture?.id.generation ?? 0
      let drawn = panel.drawn?.generation ?? 0
      return "\(number) bound=\(id) picture=\(picture) drawn=\(drawn) key=\(window.isKeyWindow) "
        + "visible=\(window.occlusionState.contains(.visible)) input=\(session.focused(panel))"
    }
    guard !state.isEmpty else { return }
    let message = "\(phase) active=\(NSApp.isActive) " + state.joined(separator: " | ")
    if message != previous {
      previous = message
      Self.report(message)
    }
  }

  func step(_ session: ProbeSession) throws {
    logState(session)
    let lime = session.panels[1]
    let plum = session.panels[2]
    switch phase {
    case .opening:
      guard let lime, let plum, try ready(lime), try ready(plum) else { return }
      if let window = lime.window, !NSApp.isActive {
        // A command-line executable cannot always bring itself to the foreground.
        // Wait for the hosted driver or a person to select the app before changing key windows.
        guard window.occlusionState.contains(.visible), !requestedActivation else { return }
        requestedActivation = true
        Self.report("waiting for foreground")
        return
      }
      first = lime.id
      second = plum.id
      guard first != second, first?.session == second?.session else {
        throw ProbeError("Expected two separate displays in one session.")
      }
      phase = .first
      activate(lime)
    case .first:
      guard let lime, let plum, session.focused(lime) else { return }
      // A key before the first click must never make it to Android.
      try typeA(in: lime, down: true)
      try typeA(in: lime, down: false)
      try click(lime)
      try holdAUntilFocusLoss(lime)
      phase = .second
      activate(plum)
    case .second:
      guard let lime, let plum, session.focused(plum) else { return }
      scroll(plum, accepted: false)
      session.back(in: plum)
      try typeA(in: plum, down: false)
      try typeA(in: plum, down: true)
      try typeA(in: plum, down: false)
      try click(plum)
      scroll(plum, accepted: true)
      // Revoke typing while holding a modifier. Its up must precede the next click.
      session.key(.flagsChanged(isDown: true), code: 0x38, in: plum)
      expected.append(Input(plum, "down", keyCode: 59))
      session.touch(
        .down, at: CGPoint(x: plum.content.minX - 1, y: plum.content.midY), in: plum)
      expected.append(Input(plum, "up", keyCode: 59))
      session.key(.flagsChanged(isDown: false), code: 0x38, in: plum)
      try typeA(in: plum, down: true)
      try typeA(in: plum, down: false)
      try click(plum)
      phase = .resizing
      if let window = lime.window {
        window.setContentSize(NSSize(width: 480, height: 320))
      } else {
        lime.desired = VirtualWindowGeometry(width: 240, height: 160, density: 160)
        session.resize(lime)
      }
      guard lime.picture?.id == first else { throw ProbeError("Resize lost the last picture.") }
    case .resizing:
      guard let lime, let plum, let id = lime.id, id != first, try ready(lime) else { return }
      guard id.generation > (first?.generation ?? 0), lime.geometry == lime.desired,
        lime.geometry.width > lime.geometry.height,
        plum.picture?.id == second, session.focused(plum)
      else { throw ProbeError("Resize disturbed the other window or rebound the wrong size.") }
      replacement = id
      try tapA(plum)
      phase = .resized
      activate(lime)
    case .resized:
      guard let lime, let plum, session.focused(lime) else { return }
      // The old click cannot enable typing on the replacement generation.
      try typeA(in: lime, down: true)
      try typeA(in: lime, down: false)
      try click(lime, x: 0.75, y: 0.125)
      try holdAUntilFocusLoss(lime)
      phase = .returning
      activate(plum)
    case .returning:
      guard let lime, let plum, session.focused(plum) else { return }
      try typeA(in: plum, down: false)
      try click(plum)
      phase = .closing
      close(lime)
    case .closing:
      guard lime == nil, let plum else { return }
      guard plum.id == second, plum.picture?.id == second, session.focused(plum) else {
        throw ProbeError("Closing Lime disturbed Plum.")
      }
      try tapA(plum)
      if let window = plum.window {
        guard let canvas = window.firstResponder as? Canvas else {
          throw ProbeError("Plum lost its first responder when Lime closed.")
        }
        canvas.androidBack(nil)
      } else {
        session.back(in: plum)
      }
      expected.append(Input(plum, "down", keyCode: 4))
      expected.append(Input(plum, "up", keyCode: 4))
      phase = .done
      close(plum)
    case .done: break
    }
  }

  private func ready(_ panel: ProbePanel) throws -> Bool {
    guard let id = panel.id, panel.picture?.id == id else { return false }
    if panel.window == nil {
      if phase == .opening, panel.drawn != id {
        panel.session.select(panel)
        guard !panel.session.focused(panel) else {
          throw ProbeError("Input was enabled before the first draw.")
        }
      }
      let size = panel.geometry
      guard
        let bitmap = CGContext(
          data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw ProbeError("Could not draw offscreen.") }
      panel.draw(in: bitmap, bounds: panel.content)
      // Launch produces version one. Click, key release and resize advance it to four.
      let version: UInt8 = phase == .opening ? 1 : 4
      guard let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self),
        bytes[0] == version * 40, bytes[1] == version &* 90, bytes[2] == 255 - bytes[0],
        bytes[0] + 1 == bytes[4], bytes[1] &+ 1 == bytes[bitmap.bytesPerRow + 1]
      else { throw ProbeError("The synthetic picture is blank, flipped or has swapped channels.") }
    }
    return panel.drawn == id
  }

  private func activate(_ panel: ProbePanel) {
    if let window = panel.window {
      window.makeKeyAndOrderFront(nil)
      if !NSApp.isActive { NSApp.activate() }
      panel.session.updateFocus()
    } else {
      panel.session.select(panel)
    }
  }

  private func close(_ panel: ProbePanel) {
    if let window = panel.window {
      window.performClose(nil)
    } else {
      panel.session.close(panel)
    }
  }

  private func click(_ panel: ProbePanel, x: CGFloat = 0.5, y: CGFloat = 0.5) throws {
    let rect = panel.content
    let point = CGPoint(x: rect.minX + x * rect.width, y: rect.maxY - y * rect.height)
    let pixelX = Int(x * CGFloat(panel.geometry.width))
    let pixelY = Int(y * CGFloat(panel.geometry.height))
    for action in [VirtualTouchAction.down, .up] {
      if let window = panel.window {
        guard let canvas = window.contentView as? Canvas,
          let event = NSEvent.mouseEvent(
            with: action == .down ? .leftMouseDown : .leftMouseUp,
            location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
            pressure: 1)
        else { throw ProbeError("Cannot create the test click.") }
        if action == .down { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
      } else {
        panel.session.touch(action, at: point, in: panel)
      }
      expected.append(Input(panel, action.rawValue, x: pixelX, y: pixelY))
    }
  }

  private func holdAUntilFocusLoss(_ panel: ProbePanel) throws {
    try typeA(in: panel, down: true)
    expected.append(Input(panel, "down", keyCode: 29))
    // Switching windows must release A on the generation that received the down.
    expected.append(Input(panel, "up", keyCode: 29))
  }

  private func tapA(_ panel: ProbePanel) throws {
    for down in [true, false] {
      try typeA(in: panel, down: down)
      expected.append(Input(panel, down ? "down" : "up", keyCode: 29))
    }
  }

  private func scroll(_ panel: ProbePanel, accepted: Bool) {
    let rect = panel.content
    let point = CGPoint(x: rect.midX, y: rect.midY)
    let session = panel.session
    session.scroll(.began, at: point, in: panel, dx: 0, dy: -rect.height / 4, precise: true)
    session.scroll(.ended, at: point, in: panel, dx: 0, dy: 0, precise: true)
    session.scroll(.momentum, at: point, in: panel, dx: 0, dy: -rect.height / 4, precise: true)
    guard accepted else { return }
    let x = panel.geometry.width / 2
    let height = panel.geometry.height
    expected.append(Input(panel, "down", x: x, y: height / 2))
    expected.append(Input(panel, "move", x: x, y: height / 4))
    expected.append(Input(panel, "up", x: x, y: height / 4))
  }

  private func typeA(in panel: ProbePanel, down: Bool) throws {
    if let window = panel.window {
      guard let canvas = window.firstResponder as? Canvas,
        let event = NSEvent.keyEvent(
          with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "a",
          charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)
      else { throw ProbeError("The guest canvas did not receive keyboard focus.") }
      if down { canvas.keyDown(with: event) } else { canvas.keyUp(with: event) }
    } else {
      panel.session.key(down ? .keyDown(isRepeat: false) : .keyUp, code: 0, in: panel)
    }
  }

  private struct Input: Decodable, Equatable {
    let window: Int64
    let generation: Int64?
    let op: String
    let action: String?
    let keyCode: Int?
    let x: Int?
    let y: Int?

    @MainActor
    init(_ panel: ProbePanel, _ action: String, keyCode: Int? = nil, x: Int? = nil, y: Int? = nil) {
      window = panel.number
      generation = panel.id?.generation
      op = keyCode == nil ? "vdm.touch" : "vdm.key"
      self.action = action
      self.keyCode = keyCode
      self.x = x
      self.y = y
    }
  }

  func verify(_ trace: URL) throws {
    let commands = try Data(contentsOf: trace).split(separator: 10).map {
      try JSONDecoder().decode(Input.self, from: Data($0))
    }
    let closes = commands.filter { $0.op == "vdm.close" }
    let resizes = commands.filter { $0.op == "vdm.resize" }
    guard phase == .done, let first, let second, let replacement,
      commands.filter({ $0.op == "vdm.key" || $0.op == "vdm.touch" }) == expected,
      commands.filter({ $0.op == "vdm.launch" }).count == 2,
      resizes.count == 1, resizes[0].window == 1, resizes[0].generation == first.generation,
      closes.map(\.window) == [1, 2],
      closes.map(\.generation) == [replacement.generation, second.generation]
    else {
      throw ProbeError("The guest did not receive the expected input, resize and close sequence.")
    }
  }
}
