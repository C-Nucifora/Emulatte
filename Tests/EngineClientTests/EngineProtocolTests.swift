import Testing

@testable import EngineClient

@Suite("Engine command wire format")
struct EngineCommandEncodingTests {
  @Test func hotplugResizeAndUnplugLines() throws {
    let plug = EngineCommand.display(1, width: 1080, height: 2400)
    let resize = EngineCommand.display(1, width: 2400, height: 1080, refreshRate: 120)

    #expect(try plug.encoded() == "display 1 1080 2400 60")
    #expect(try resize.encoded() == "display 1 2400 1080 120")
    #expect(try EngineCommand.displayOff(1).encoded() == "display 1 off")
  }

  @Test(arguments: [0, 15])
  func acceptsFirstAndLastDisplay(index: Int) throws {
    let display = EngineCommand.display(index, width: 64, height: 8192, refreshRate: 240)

    #expect(try display.encoded() == "display \(index) 64 8192 240")
    #expect(try EngineCommand.displayOff(index).encoded() == "display \(index) off")
    #expect(try EngineCommand.touch(display: index, contacts: []).encoded() == "touch \(index)")
  }

  @Test(arguments: [Int.min, -1, 16, Int.max])
  func rejectsDisplayOutsideRange(index: Int) {
    let commands: [EngineCommand] = [
      .display(index, width: 1080, height: 2400),
      .displayOff(index),
      .touch(display: index, contacts: []),
    ]
    let error = EngineError.invalidCommand("display \(index) is not in 0 to 15")

    for command in commands {
      #expect(throws: error) { try command.encoded() }
    }
  }

  @Test func touchKeepsContactOrderAndReleasesByOmission() throws {
    let first = TouchContact(id: 7, x: 0, y: 1)
    let second = TouchContact(id: 2, x: 1, y: 0)
    func line(_ contacts: [TouchContact]) throws -> String {
      try EngineCommand.touch(display: 3, contacts: contacts).encoded()
    }

    #expect(try line([first]) == "touch 3 7:0:32767")
    #expect(try line([first, second]) == "touch 3 7:0:32767 2:32767:0")
    #expect(try line([second]) == "touch 3 2:32767:0")
    #expect(try line([]) == "touch 3")
  }

  @Test(
    arguments: [
      (0, 0),
      (0.25, 8192),
      (0.5, 16384),
      (1, 32767),
      (-0.5, 0),
      (1.5, 32767),
      (.nan, 0),
      (-Double.infinity, 0),
      (.infinity, 32767),
    ] as [(Double, Int)])
  func touchPositionsScaleAndClamp(fraction: Double, expected: Int) throws {
    let contact = TouchContact(id: .max, x: fraction, y: fraction)
    let command = EngineCommand.touch(display: 0, contacts: [contact])

    #expect(try command.encoded() == "touch 0 4294967295:\(expected):\(expected)")
  }

  @Test(arguments: [UInt16(1), 30, 143, 248])
  func keyPressAndRelease(code: UInt16) throws {
    #expect(try EngineCommand.key(code: code, isDown: true).encoded() == "key \(code) 1")
    #expect(try EngineCommand.key(code: code, isDown: false).encoded() == "key \(code) 0")
  }

  @Test func pauseAndResume() throws {
    #expect(try EngineCommand.pause.encoded() == "pause")
    #expect(try EngineCommand.resume.encoded() == "resume")
  }
}

@Suite("Engine gamepad wire format")
struct GamepadEncodingTests {
  @Test func defaultReportReleasesEveryControl() throws {
    let command = EngineCommand.gamepad(GamepadReport())

    #expect(try command.encoded() == "gamepad 0 0 0 0 0 0 0 0 0")
  }

  @Test(
    arguments: [
      (.a, 1),
      (.b, 2),
      (.x, 4),
      (.y, 8),
      (.leftShoulder, 16),
      (.rightShoulder, 32),
      (.leftStick, 4096),
      (.rightStick, 8192),
      (.start, 16384),
      (.select, 32768),
      (.mode, 65536),
    ] as [(GamepadReport.Buttons, UInt32)])
  func buttonMask(button: GamepadReport.Buttons, mask: UInt32) {
    var report = GamepadReport()
    report.buttons = button

    #expect(report.encoded == "gamepad \(mask) 0 0 0 0 0 0 0 0")
  }

  @Test func fieldsKeepTheirWireOrder() throws {
    var report = GamepadReport()
    report.buttons = [.a, .mode]
    report.leftX = 1
    report.leftY = -1
    report.rightX = 0.5
    report.rightY = -0.5
    report.leftTrigger = 0.25
    report.rightTrigger = 0.75
    report.hatX = 1
    report.hatY = -1

    #expect(
      try EngineCommand.gamepad(report).encoded()
        == "gamepad 65537 32767 -32768 16384 -16384 256 767 1 -1")
  }

  @Test func clampsFiniteValuesOutsideTheirRanges() {
    var report = GamepadReport()
    report.leftX = 2
    report.leftY = -2
    report.rightX = -2
    report.rightY = 2
    report.leftTrigger = -1
    report.rightTrigger = 2
    report.hatX = .min
    report.hatY = .max

    #expect(report.encoded == "gamepad 0 32767 -32768 -32768 32767 0 1023 -1 1")
    report.hatX = .max
    report.hatY = .min
    #expect(report.encoded == "gamepad 0 32767 -32768 -32768 32767 0 1023 1 -1")
  }

  @Test func eachStickDirectionUsesItsOwnScale() {
    var report = GamepadReport()
    report.leftX = 0.75
    report.leftY = -0.75
    #expect(report.encoded == "gamepad 0 24575 -24576 0 0 0 0 0 0")
  }

  @Test(arguments: [Float.nan, .infinity, -Float.infinity])
  func nonFiniteSticksStayCentred(value: Float) {
    var report = GamepadReport()
    report.leftX = value
    report.leftY = value
    report.rightX = value
    report.rightY = value

    #expect(report.encoded == "gamepad 0 0 0 0 0 0 0 0 0")
  }

  @Test func triggerRoundsAtHalfOfOneStep() {
    var report = GamepadReport()
    report.leftTrigger = 0.5 / 1023
    report.rightTrigger = report.leftTrigger.nextDown
    #expect(report.encoded == "gamepad 0 0 0 0 0 1 0 0 0")
  }

  @Test(arguments: [Float.nan, -Float.infinity])
  func invalidTriggersStayReleased(value: Float) {
    var report = GamepadReport()
    report.leftTrigger = value
    report.rightTrigger = value

    #expect(report.encoded == "gamepad 0 0 0 0 0 0 0 0 0")
  }
}

@Suite("Engine event wire format")
struct EngineEventParsingTests {
  @Test func layoutFields() throws {
    let event = try EngineEvent(line: "frames 2 9 1080 2400 4352 1 shm:/avo frame 2")

    #expect(
      event
        == .layout(
          EngineFrameLayout(
            display: 2, generation: 9, width: 1080, height: 2400, bytesPerRow: 4352,
            pixelFormat: .rgba, sharedMemoryName: "/avo frame 2")))
  }

  @Test func displayLifecycle() throws {
    let lines = [
      "frames 15 1 64 128 256 0 shm:/a",
      "frame 15 1",
      "frames 15 4294967295 128 64 512 0 shm:/b",
      "frame 15 18446744073709551615",
      "frames-off 15",
    ]
    let events = try lines.map { line in try EngineEvent(line: line) }

    #expect(
      events == [
        .layout(
          EngineFrameLayout(
            display: 15, generation: 1, width: 64, height: 128, bytesPerRow: 256,
            pixelFormat: .bgra, sharedMemoryName: "/a")),
        .frame(display: 15, sequence: 1),
        .layout(
          EngineFrameLayout(
            display: 15, generation: .max, width: 128, height: 64, bytesPerRow: 512,
            pixelFormat: .bgra, sharedMemoryName: "/b")),
        .frame(display: 15, sequence: .max),
        .framesOff(display: 15),
      ])
  }

  @Test func pauseAndResume() throws {
    #expect(try EngineEvent(line: "paused") == .paused)
    #expect(try EngineEvent(line: "resumed 0") == .resumed(after: .zero))
    #expect(try EngineEvent(line: "resumed 1500") == .resumed(after: .milliseconds(1500)))
  }

  @Test(arguments: ["gpu active Apple M4", "frames-ready 0", "Frame 0 1", ""])
  func keepsUnknownLinesWhole(line: String) throws {
    #expect(try EngineEvent(line: line) == .other(line))
  }

  /// Engines before `private-sound` send this line once at start. Nothing
  /// listens for it, so it is one more unknown event and never an error.
  @Test func anOlderEnginesAudioLineIsAnUnknownEvent() throws {
    let line = "audio playback 8 shm:/avo.42.audio"
    #expect(try EngineEvent(line: line) == .other(line))
  }

  @Test(arguments: [
    // Layout: missing or extra separators.
    "frames",
    "frames 0 1 1080 2400 4320 0",
    "frames  0 1 1080 2400 4320 0 shm:/a",
    // Layout: each field in turn.
    "frames -1 1 1080 2400 4320 0 shm:/a",
    "frames 16 1 1080 2400 4320 0 shm:/a",
    "frames 0 -1 1080 2400 4320 0 shm:/a",
    "frames 0 4294967296 1080 2400 4320 0 shm:/a",
    "frames 0 1 0 2400 4320 0 shm:/a",
    "frames 0 1 wide 2400 4320 0 shm:/a",
    "frames 0 1 1080 0 4320 0 shm:/a",
    "frames 0 1 1080 tall 4320 0 shm:/a",
    "frames 0 1 1080 2400 4319 0 shm:/a",
    "frames 0 1 4294967295 1 4294967295 0 shm:/a",
    "frames 0 1 1080 2400 stride 0 shm:/a",
    "frames 0 1 1080 2400 4320 2 shm:/a",
    "frames 0 1 1080 2400 4320 bgra shm:/a",
    "frames 0 1 1080 2400 4320 0 /a",
    "frames 0 1 1080 2400 4320 0 shm:a",
    "frames 0 1 1080 2400 4320 0 shm:/",
    "frames 0 1 1080 2400 4320 0 shm:/a\0b",
    // Frames.
    "frame",
    "frame 0",
    "frame 16 1",
    "frame x 1",
    "frame 0 -1",
    "frame 0 0",
    "frame 0 18446744073709551616",
    "frame 0 1 2",
    "frame  0 1",
    // Unplugging.
    "frames-off",
    "frames-off -1",
    "frames-off 16",
    "frames-off 0 1",
    // Pause and resume.
    "paused now",
    "paused ",
    "resumed",
    "resumed soon",
    "resumed -5",
    "resumed 1.5",
    "resumed 9223372036854775808",
    "resumed 1 2",
  ])
  func rejectsMalformedKnownEvents(line: String) {
    #expect(throws: EngineError.protocolViolation(line: line)) {
      try EngineEvent(line: line)
    }
  }
}
