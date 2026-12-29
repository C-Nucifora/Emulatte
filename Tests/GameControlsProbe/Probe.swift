import AppKit
import EngineClient
import GameControls
import PlayerCore
import PlayerInput

/// The lab confirms each step in the Android test game before asking for the next.
/// Keep the engine connection open until Android reports the last finger lifting.
@main
@MainActor
struct GameControlsProbe {
  enum Problem: Error { case arguments, unexpectedStep, unmappedKey }

  static func main() async {
    do {
      try await play()
    } catch {
      FileHandle.standardError.write(Data("Game controls check failed. \(error)\n".utf8))
      exit(1)
    }
  }

  private static func play() async throws {
    let args = CommandLine.arguments
    guard args.count == 3, args[1].hasPrefix("/"), let port = Int(args[2]), (1...15).contains(port)
    else { throw Problem.arguments }
    let control = try EngineControl(socketPath: args[1])
    defer { control.close() }
    let frame = NSRect(x: 0, y: 0, width: 720, height: 1280)
    let input = InputView(frame: frame, display: port, control: control)
    let fingers = GameTouches { contacts in
      input.setGameContacts(contacts)
      let points = contacts.map { "\($0.id) \($0.x) \($0.y)" }
      say((["contacts"] + points).joined(separator: " "))
    }
    let profile = ControlPresets.movementAndSkills.profile(aspect: frame.width / frame.height)
    let session = try ControlsSession(
      profile: profile, width: frame.width, height: frame.height, sink: fingers)
    defer { withExtendedLifetime(fingers) { session.close() } }
    var order = KeyOrder()
    func key(_ code: UInt16, down: Bool, at time: Double) throws {
      let event = ControlsKeyEvent(code: code, isDown: down, time: time)
      guard order.route(event, to: session, typing: .off) else { throw Problem.unmappedKey }
    }

    var lines = FileHandle.standardInput.bytes.lines.makeAsyncIterator()
    func step(_ name: String, perform: () throws -> Void) async throws {
      guard try await lines.next() == name else { throw Problem.unexpectedStep }
      try perform()
      say(name)
    }
    do {
      for (start, loseFocus) in [(1.0, false), (2.0, true)] {
        try await step("down") { try key(13, down: true, at: start) }  // W
        try await step("move") { session.tick(at: start + 0.1) }
        try await step("press") { try key(40, down: true, at: start + 0.2) }  // K
        if loseFocus {
          try await step("focus-lost") {
            order.reset()
            session.focusLost()
          }
        } else {
          try await step("release") { try key(40, down: false, at: start + 0.3) }
          try await step("lift") { try key(13, down: false, at: start + 0.4) }
        }
      }
      try await step("instant") {
        var instant = profile
        guard let index = instant.controls.firstIndex(where: { $0.id == "move" }),
          case .joystick(var stick) = instant.controls[index].kind
        else { throw Problem.unmappedKey }
        stick.travelTime = 0
        instant.controls[index].kind = .joystick(stick)
        try session.load(instant)
        try key(13, down: true, at: 3)  // W sends the centre and forward positions together.
      }
      try await step("lift") { try key(13, down: false, at: 3.1) }
      try await step("done") {}
    } catch {
      session.focusLost()
      try? await control.perform(.touch(display: port, contacts: []))
      throw error
    }
  }

  private static func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
  }
}
