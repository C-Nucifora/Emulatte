import Foundation
import Testing

@testable import PlayerCore

@Suite("Virtual device control session")
struct VirtualDeviceSessionTests {
  private typealias Header = VirtualDeviceReply.Window
  private let session = UUID()
  private let size = VirtualWindowGeometry(width: 800, height: 600, density: 240)
  private let larger = VirtualWindowGeometry(width: 1920, height: 1080, density: 320)
  private let header = Header(window: 42, generation: 7, display: 19)

  private var id: VirtualWindowID {
    VirtualWindowID(session: session, window: header.window, generation: header.generation)
  }

  private func opened(bound: Bool = true) throws -> VirtualDeviceSession {
    var control = VirtualDeviceSession()
    _ = try control.receive(.ready(session: session, association: 12, device: 3))
    _ = try control.open(window: id.window, package: "org.test", geometry: size, ime: .hide)
    _ = try control.receive(.success(request: 1, window: header))
    if bound { _ = try control.send(.bound, to: id) }
    return control
  }

  private func checkFrame(
    _ frame: Data, _ expected: [String: Any], sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let size = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
    #expect(frame.count == 4 + size, sourceLocation: sourceLocation)
    let message = try #require(
      try JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? NSDictionary)
    #expect(message == NSDictionary(dictionary: expected), sourceLocation: sourceLocation)
  }

  @Test func waitsForConsentAndReservesNumbersUntilAndroidAnswers() throws {
    var control = VirtualDeviceSession()
    #expect(throws: VirtualDeviceError.notReady) {
      try control.open(window: 0, package: "one", geometry: size, ime: .local)
    }
    #expect(try control.receive(.pending).events == [.pending])
    #expect(throws: VirtualDeviceError.notReady) {
      try control.open(window: 0, package: "one", geometry: size, ime: .local)
    }
    let ready = try control.receive(.ready(session: session, association: 12, device: 3))
    #expect(ready.events == [.ready(session: session, association: 12, device: 3)])
    let open = try control.open(window: 0, package: "one", geometry: size, ime: .local)
    try checkFrame(
      open,
      [
        "v": 1, "op": "vdm.open", "request": 1, "window": 0, "package": "one", "mode": "cpu",
        "width": 800, "height": 600, "density": 240, "ime": "local",
      ])
    #expect(throws: VirtualDeviceError.duplicateWindow) {
      try control.open(window: 0, package: "two", geometry: size, ime: .hide)
    }
    _ = try control.open(window: .min, package: "two", geometry: larger, ime: .fallback)
    #expect(try control.receive(.rejected(request: 1)).events == [.openRejected(window: 0)])
    let high = Header(window: .min, generation: 9_007_199_254_740_993, display: 9)
    let received = try control.receive(.success(request: 2, window: high))
    let largeID = VirtualWindowID(session: session, window: .min, generation: high.generation)
    #expect(received.events == [.bind(largeID, geometry: larger, display: 9)])
    #expect(received.frames.isEmpty)
    #expect(throws: VirtualDeviceError.duplicateWindow) {
      try control.open(window: .min, package: "three", geometry: size, ime: .hide)
    }
    _ = try control.open(window: 0, package: "one", geometry: size, ime: .hide)
    let close = try #require(try control.send(.close, to: largeID).first)
    try checkFrame(
      close,
      [
        "v": 1, "op": "vdm.close", "request": 4, "window": Int64.min, "generation": high.generation,
      ])
  }

  @Test func launchNeedsAnExplicitBindForTheExactTuple() throws {
    var control = try opened(bound: false)
    let launch = VirtualWindowCommand.launch(activity: "org.test.Main")
    for stale in [
      VirtualWindowID(session: UUID(), window: 42, generation: 7),
      VirtualWindowID(session: session, window: 43, generation: 7),
      VirtualWindowID(session: session, window: 42, generation: 6),
    ] {
      #expect(throws: VirtualDeviceError.staleWindow) { try control.send(.bound, to: stale) }
      #expect(throws: VirtualDeviceError.staleWindow) { try control.send(.close, to: stale) }
    }
    for command in [launch, .key(.down, keyCode: 4), .touch(.down, pointer: 0, x: 0, y: 0)] {
      #expect(throws: VirtualDeviceError.notBound) { try control.send(command, to: id) }
    }
    #expect(try control.send(.bound, to: id).isEmpty)
    let frame = try #require(try control.send(launch, to: id).first)
    try checkFrame(
      frame,
      [
        "v": 1, "op": "vdm.launch", "request": 2, "window": 42, "generation": 7,
        "activity": "org.test.Main",
      ])
    let event = try control.receive(.top(header, package: "org.test", activity: "org.test.Main"))
    #expect(event.events == [.top(id, package: "org.test", activity: "org.test.Main")])
    #expect(try control.receive(.success(request: 2, window: header)).events == [.launched(id)])
  }

  @Test func twoWindowsShareReplyOrderButKeepIndependentTouchscreens() throws {
    var control = try opened()
    let other = VirtualWindowID(session: session, window: -5, generation: 10)
    let otherHeader = Header(window: -5, generation: 10, display: 8)
    _ = try control.open(window: -5, package: "org.other", geometry: size, ime: .fallback)
    _ = try control.receive(.success(request: 2, window: otherHeader))
    _ = try control.send(.bound, to: other)

    let down = VirtualWindowCommand.touch(.down, pointer: 0, x: 0, y: 0)
    _ = try control.send(down, to: id)
    _ = try control.send(down, to: other)
    let resize = try control.send(.resize(larger), to: id)
    #expect(resize.count == 2)
    let move = try #require(
      try control.send(.touch(.move, pointer: 0, x: 4, y: 5), to: other).first)
    try checkFrame(
      move,
      [
        "v": 1, "op": "vdm.touch", "request": 7, "window": -5, "generation": 10, "pointer": 0,
        "action": "move", "x": 4, "y": 5,
      ])
    _ = try control.receive(.success(request: 3, window: header))
    _ = try control.receive(.success(request: 4, window: otherHeader))
    _ = try control.receive(.success(request: 5, window: header))
    let next = Header(window: 42, generation: 15, display: 19)
    _ = try control.receive(.success(request: 6, window: next))
    _ = try control.receive(.success(request: 7, window: otherHeader))
    #expect(try control.receive(.stopped(next)).frames.isEmpty)
    #expect(try control.send(.releaseInput, to: other).count == 1)
    #expect(control.disconnect() == [.retire(other), .disconnected])
  }

  @Test func resizeCanSupersedeAnUnfinishedFrameBind() throws {
    var control = try opened(bound: false)
    _ = try control.send(.resize(larger), to: id)
    _ = try control.send(.bound, to: id)
    #expect(throws: VirtualDeviceError.busy) { try control.send(.launch(activity: "A"), to: id) }
    let next = Header(window: 42, generation: 9, display: 19)
    _ = try control.receive(.success(request: 2, window: next))
    #expect(throws: VirtualDeviceError.staleWindow) { try control.send(.bound, to: id) }
    let nextID = VirtualWindowID(session: session, window: 42, generation: 9)
    #expect(throws: VirtualDeviceError.notBound) {
      try control.send(.launch(activity: "A"), to: nextID)
    }
  }

  @Test func rejectsBadGeometryAndInputWithoutSpendingRequests() throws {
    var control = try opened()
    for geometry in [
      VirtualWindowGeometry(width: 0, height: 1, density: 1),
      VirtualWindowGeometry(width: 1, height: -1, density: 1),
      VirtualWindowGeometry(width: 1, height: 1, density: Int.max),
      VirtualWindowGeometry(width: Int(Int32.max), height: Int(Int32.max), density: 1),
    ] {
      #expect(throws: VirtualDeviceError.invalidArgument) {
        try control.open(window: 1, package: "org.test", geometry: geometry, ime: .hide)
      }
      #expect(throws: VirtualDeviceError.invalidArgument) {
        try control.send(.resize(geometry), to: id)
      }
    }
    for command: VirtualWindowCommand in [
      .launch(activity: ""), .key(.down, keyCode: -1), .key(.up, keyCode: 29),
      .key(.down, keyCode: Int.max), .touch(.down, pointer: 16, x: 1, y: 2),
      .touch(.down, pointer: -1, x: 0, y: 0), .touch(.down, pointer: 1, x: 800, y: 0),
      .touch(.down, pointer: 1, x: 0, y: 600), .touch(.down, pointer: 1, x: -1, y: 1),
      .touch(.move, pointer: 1, x: 1, y: 1), .touch(.up, pointer: 1, x: 1, y: 1),
    ] {
      #expect(throws: VirtualDeviceError.invalidArgument) { try control.send(command, to: id) }
    }
    let ime = try #require(try control.send(.ime(.fallback), to: id).first)
    try checkFrame(
      ime,
      [
        "v": 1, "op": "vdm.ime", "request": 2, "window": 42, "generation": 7, "ime": "fallback",
      ])
    #expect(try control.receive(.rejected(request: 2)).events == [.rejected(id, .ime)])
  }

  @Test func releasesOnlyHeldInputAndWaitsForTheNewBindingOnResize() throws {
    var control = try opened()
    let key = try #require(try control.send(.key(.down, keyCode: 29), to: id).first)
    try checkFrame(
      key,
      [
        "v": 1, "op": "vdm.key", "request": 2, "window": 42, "generation": 7, "keyCode": 29,
        "action": "down",
      ])
    let down = VirtualWindowCommand.touch(.down, pointer: 15, x: 799, y: 599)
    let touch = try #require(try control.send(down, to: id).first)
    try checkFrame(
      touch,
      [
        "v": 1, "op": "vdm.touch", "request": 3, "window": 42, "generation": 7, "pointer": 15,
        "action": "down", "x": 799, "y": 599,
      ])
    #expect(throws: VirtualDeviceError.invalidArgument) { try control.send(down, to: id) }
    _ = try control.send(.touch(.move, pointer: 15, x: 100, y: 200), to: id)
    _ = try control.send(.touch(.down, pointer: 0, x: 7, y: 8), to: id)
    _ = try control.send(.touch(.up, pointer: 0, x: 7, y: 8), to: id)
    let frames = try control.send(.resize(larger), to: id)
    try #require(frames.count == 3)
    try checkFrame(
      frames[0],
      [
        "v": 1, "op": "vdm.key", "request": 7, "window": 42, "generation": 7, "keyCode": 29,
        "action": "up",
      ])
    try checkFrame(
      frames[1],
      [
        "v": 1, "op": "vdm.touch", "request": 8, "window": 42, "generation": 7, "pointer": 15,
        "action": "cancel", "x": 100, "y": 200,
      ])
    try checkFrame(
      frames[2],
      [
        "v": 1, "op": "vdm.resize", "request": 9, "window": 42, "generation": 7, "width": 1920,
        "height": 1080, "density": 320,
      ])
    for request: Int64 in 2...8 {
      #expect(try control.receive(.success(request: request, window: header)).events.isEmpty)
    }
    #expect(throws: VirtualDeviceError.busy) { try control.send(down, to: id) }
    #expect(throws: VirtualDeviceError.busy) { try control.send(.resize(size), to: id) }
    let replacement = Header(window: 42, generation: 13, display: 19)
    let next = VirtualWindowID(session: session, window: 42, generation: 13)
    let resized = try control.receive(.success(request: 9, window: replacement))
    #expect(resized.events == [.retire(id), .bind(next, geometry: larger, display: 19)])
    #expect(resized.frames.isEmpty)
    #expect(throws: VirtualDeviceError.staleWindow) { try control.send(down, to: id) }
    #expect(throws: VirtualDeviceError.notBound) { try control.send(down, to: next) }
    _ = try control.send(.bound, to: next)
    _ = try control.send(.touch(.down, pointer: 0, x: 1919, y: 1079), to: next)
    #expect(try control.send(.releaseInput, to: next).count == 1)
    #expect(try control.send(.releaseInput, to: next).isEmpty)
  }

  @Test(arguments: [false, true])
  func resizeRetriesOnlyRejectedReleasesBeforeRebinding(reuseInput: Bool) throws {
    var control = try opened()
    let smaller = VirtualWindowGeometry(width: 320, height: 180, density: 240)
    let replacement = Header(window: 42, generation: 13, display: 19)
    let next = VirtualWindowID(session: session, window: 42, generation: 13)
    let key = VirtualWindowCommand.key(.down, keyCode: 29)
    _ = try control.send(key, to: id)
    _ = try control.send(.key(.down, keyCode: 30), to: id)
    _ = try control.send(.touch(.down, pointer: 3, x: 799, y: 599), to: id)
    for request: Int64 in 2...4 {
      _ = try control.receive(.success(request: request, window: header))
    }
    #expect(try control.send(.resize(smaller), to: id).count == 4)
    #expect(try control.receive(.rejected(request: 5)).events == [.rejected(id, .key)])
    _ = try control.receive(.success(request: 6, window: header))
    #expect(try control.receive(.rejected(request: 7)).events == [.rejected(id, .touch)])

    // Focus loss or a pause during resize need not produce another input command.
    let resized = try control.receive(.success(request: 8, window: replacement))
    #expect(resized.events == [.retire(id), .bind(next, geometry: smaller, display: 19)])
    try #require(resized.frames.count == 2)
    try checkFrame(
      resized.frames[0],
      [
        "v": 1, "op": "vdm.key", "request": 9, "window": 42, "generation": 13,
        "action": "up", "keyCode": 29,
      ])
    try checkFrame(
      resized.frames[1],
      [
        "v": 1, "op": "vdm.touch", "request": 10, "window": 42, "generation": 13,
        "action": "cancel", "pointer": 3, "x": 319, "y": 179,
      ])
    #expect(try control.send(.releaseInput, to: next).isEmpty)
    if reuseInput {
      _ = try control.send(.bound, to: next)
      _ = try control.send(key, to: next)
      _ = try control.send(.touch(.down, pointer: 3, x: 11, y: 12), to: next)
      _ = try control.receive(.success(request: 9, window: replacement))
      _ = try control.receive(.success(request: 10, window: replacement))
    } else {
      for request: Int64 in 9...10 {
        let rejected = try control.receive(.rejected(request: request))
        #expect(rejected.frames.isEmpty)
        #expect(rejected.events == [.rejected(next, request == 9 ? .key : .touch)])
      }
    }
    let releases = try control.send(.releaseInput, to: next)
    try #require(releases.count == 2)
    try checkFrame(
      releases[1],
      [
        "v": 1, "op": "vdm.touch", "request": reuseInput ? 14 : 12, "window": 42,
        "generation": 13, "action": "cancel", "pointer": 3,
        "x": reuseInput ? 11 : 319, "y": reuseInput ? 12 : 179,
      ])
    #expect(try control.send(.releaseInput, to: next).isEmpty)
  }

  @Test(arguments: [true, false])
  func resizeRecoversAnEarlierRejectedKeyUpBeforeAQueuedClose(resized: Bool) throws {
    var control = try opened()
    _ = try control.send(.key(.down, keyCode: 29), to: id)
    _ = try control.send(.key(.up, keyCode: 29), to: id)
    #expect(try control.send(.resize(larger), to: id).count == 1)
    #expect(try control.send(.close, to: id).isEmpty)
    _ = try control.receive(.success(request: 2, window: header))
    _ = try control.receive(.rejected(request: 3))
    let replacement = Header(window: 42, generation: 13, display: 19)
    let reply = try control.receive(
      resized ? .success(request: 4, window: replacement) : .rejected(request: 4))
    #expect(reply.events == (resized ? [.retire(id)] : [.rejected(id, .resize)]))
    let generation = resized ? replacement.generation : header.generation
    try #require(reply.frames.count == 2)
    try checkFrame(
      reply.frames[0],
      [
        "v": 1, "op": "vdm.key", "request": 5, "window": 42, "generation": generation,
        "action": "up", "keyCode": 29,
      ])
    try checkFrame(
      reply.frames[1],
      ["v": 1, "op": "vdm.close", "request": 6, "window": 42, "generation": generation])
  }

  @Test func rejectedResizeRetainsTheOldBindingAndGeometry() throws {
    var control = try opened()
    _ = try control.send(.resize(larger), to: id)
    #expect(try control.receive(.rejected(request: 2)).events == [.rejected(id, .resize)])
    #expect(throws: VirtualDeviceError.invalidArgument) {
      try control.send(.touch(.down, pointer: 0, x: 1000, y: 900), to: id)
    }
    _ = try control.send(.key(.down, keyCode: 4), to: id)
    _ = try control.send(.key(.up, keyCode: 4), to: id)
    #expect(try control.send(.releaseInput, to: id).isEmpty)
  }

  @Test(arguments: [false, true])
  func rejectedFocusReleasesNeitherLoopNorLiftNewPresses(reuse: Bool) throws {
    var control = try opened()
    let key = VirtualWindowCommand.key(.down, keyCode: 29)
    let touch = VirtualWindowCommand.touch(.down, pointer: 2, x: 13, y: 17)
    _ = try control.send(key, to: id)
    _ = try control.send(touch, to: id)
    #expect(try control.send(.releaseInput, to: id).count == 2)
    if reuse {
      _ = try control.send(key, to: id)
      _ = try control.send(touch, to: id)
    }
    for request: Int64 in 2...3 {
      _ = try control.receive(.success(request: request, window: header))
    }
    for request: Int64 in 4...5 {
      let rejected = try control.receive(.rejected(request: request))
      try #require(rejected.frames.count == (reuse ? 0 : 1))
    }
    // The guest accepts the new presses or refuses both retries.
    for request: Int64 in 6...7 {
      let result = try control.receive(
        reuse ? .success(request: request, window: header) : .rejected(request: request))
      #expect(result.frames.isEmpty)
    }
    #expect(try control.send(.releaseInput, to: id).count == 2)
  }

  @Test func inputRejectionsOnlyAffectTheMatchingPress() throws {
    var control = try opened()
    let down = VirtualWindowCommand.touch(.down, pointer: 3, x: 11, y: 12)
    _ = try control.send(down, to: id)
    #expect(try control.receive(.rejected(request: 2)).events == [.rejected(id, .touch)])
    _ = try control.send(down, to: id)
    _ = try control.send(.touch(.up, pointer: 3, x: 12, y: 13), to: id)
    _ = try control.send(down, to: id)
    _ = try control.receive(.rejected(request: 3))
    _ = try control.receive(.rejected(request: 4))
    _ = try control.receive(.success(request: 5, window: header))
    let cancel = try #require(try control.send(.releaseInput, to: id).first)
    try checkFrame(
      cancel,
      [
        "v": 1, "op": "vdm.touch", "request": 6, "window": 42, "generation": 7, "pointer": 3,
        "action": "cancel", "x": 11, "y": 12,
      ])
    _ = try control.receive(.success(request: 6, window: header))
    _ = try control.send(.key(.down, keyCode: 4), to: id)
    _ = try control.send(.key(.up, keyCode: 4), to: id)
    _ = try control.receive(.success(request: 7, window: header))
    _ = try control.receive(.rejected(request: 8))
    #expect(try control.send(.releaseInput, to: id).count == 1)
    #expect(try control.send(.releaseInput, to: id).isEmpty)
  }

  @Test(arguments: [false, true], [false, true])
  func rejectedReuseLeavesOnlyUnreleasedInputHeld(released: Bool, resize: Bool) throws {
    var control = try opened()
    let key = VirtualWindowCommand.key(.down, keyCode: 4)
    _ = try control.send(key, to: id)
    _ = try control.send(.touch(.down, pointer: 4, x: 10, y: 20), to: id)
    _ = try control.send(.touch(.move, pointer: 4, x: 30, y: 40), to: id)
    for request: Int64 in 2...4 {
      _ = try control.receive(.success(request: request, window: header))
    }

    // Reuse both inputs before Android answers either up.
    _ = try control.send(.key(.up, keyCode: 4), to: id)
    _ = try control.send(.touch(.up, pointer: 4, x: 50, y: 60), to: id)
    _ = try control.send(key, to: id)
    _ = try control.send(.touch(.down, pointer: 4, x: 70, y: 80), to: id)
    for request: Int64 in 5...6 {
      _ = try control.receive(
        released ? .success(request: request, window: header) : .rejected(request: request))
    }
    _ = try control.receive(.rejected(request: 7))
    _ = try control.receive(.rejected(request: 8))

    let frames = try control.send(resize ? .resize(larger) : .releaseInput, to: id)
    if released {
      #expect(frames.count == (resize ? 1 : 0))
      return
    }
    try #require(frames.count == (resize ? 3 : 2))
    try checkFrame(
      frames[0],
      [
        "v": 1, "op": "vdm.key", "request": 9, "window": 42, "generation": 7,
        "action": "up", "keyCode": 4,
      ])
    try checkFrame(
      frames[1],
      [
        "v": 1, "op": "vdm.touch", "request": 10, "window": 42, "generation": 7,
        "action": "cancel", "pointer": 4, "x": 30, "y": 40,
      ])
    if !resize { #expect(try control.send(.releaseInput, to: id).isEmpty) }
    for request: Int64 in 9...10 {
      _ = try control.receive(.success(request: request, window: header))
    }
    if resize {
      let replacement = Header(window: 42, generation: 13, display: 19)
      #expect(try control.receive(.success(request: 11, window: replacement)).frames.isEmpty)
    } else {
      #expect(try control.send(.releaseInput, to: id).isEmpty)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func releasesAKeyIfTheFirstDownOrItsRepeatSucceeded(first: Bool, repeated: Bool) throws {
    var control = try opened()
    let down = VirtualWindowCommand.key(.down, keyCode: 29)
    _ = try control.send(down, to: id)
    _ = try control.send(down, to: id)
    _ = try control.receive(first ? .success(request: 2, window: header) : .rejected(request: 2))
    _ = try control.receive(repeated ? .success(request: 3, window: header) : .rejected(request: 3))
    #expect(try control.send(.releaseInput, to: id).count == (first || repeated ? 1 : 0))
    #expect(try control.send(.releaseInput, to: id).isEmpty)
  }

  @Test func rejectedMoveKeepsTheLastAcceptedPointOfAReusedContact() throws {
    var control = try opened()
    _ = try control.send(.touch(.down, pointer: 3, x: 10, y: 20), to: id)
    _ = try control.send(.releaseInput, to: id)
    _ = try control.send(.touch(.down, pointer: 3, x: 30, y: 40), to: id)
    _ = try control.send(.touch(.move, pointer: 3, x: 50, y: 60), to: id)
    _ = try control.send(.touch(.move, pointer: 3, x: 70, y: 80), to: id)
    for request: Int64 in 2...5 {
      _ = try control.receive(.success(request: request, window: header))
    }
    _ = try control.receive(.rejected(request: 6))
    let cancel = try #require(try control.send(.releaseInput, to: id).first)
    try checkFrame(
      cancel,
      [
        "v": 1, "op": "vdm.touch", "request": 7, "window": 42, "generation": 7,
        "action": "cancel", "pointer": 3, "x": 50, "y": 60,
      ])
  }

  @Test func losingTheFrameConsumerReleasesInputAndRequiresANewBind() throws {
    var control = try opened()
    _ = try control.send(.key(.down, keyCode: 4), to: id)
    #expect(try control.send(.unbound, to: id).count == 1)
    #expect(throws: VirtualDeviceError.notBound) {
      try control.send(.launch(activity: "A"), to: id)
    }
    #expect(throws: VirtualDeviceError.notBound) {
      try control.send(.key(.down, keyCode: 4), to: id)
    }
    #expect(try control.send(.bound, to: id).isEmpty)
    #expect(try control.send(.launch(activity: "A"), to: id).count == 1)
  }

  @Test func aRefusedReleaseAtFrameLossDoesNotBlockTheNextClick() throws {
    var control = try opened()
    let down = VirtualWindowCommand.touch(.down, pointer: 0, x: 2, y: 1)
    _ = try control.send(down, to: id)
    _ = try control.receive(.success(request: 2, window: header))
    #expect(try control.send(.unbound, to: id).count == 1)
    let retry = try control.receive(.rejected(request: 3))
    try #require(retry.frames.count == 1)
    _ = try control.send(.bound, to: id)
    #expect(try control.send(down, to: id).count == 1)
    _ = try control.receive(.success(request: 4, window: header))
    _ = try control.receive(.success(request: 5, window: header))
    #expect(try control.send(.releaseInput, to: id).count == 1)
  }

  @Test func blockedTargetsNeverLaunchOrLeakTickets() throws {
    var control = try opened()
    let blocked = VirtualDeviceEvent.blocked(id, package: "other", activity: "other.Editor")
    for ticket: String? in [nil, "one-shot"] {
      let effects = try control.receive(
        .blocked(header, package: "other", activity: "other.Editor", ticket: ticket))
      #expect(effects.events == [blocked])
      if let ticket {
        try #require(effects.frames.count == 1)
        try checkFrame(
          effects.frames[0],
          [
            "v": 1, "op": "vdm.dismiss", "request": 2, "ticket": ticket,
          ])
        #expect(try control.receive(.success(request: 2, window: nil)).events.isEmpty)
      } else {
        #expect(effects.frames.isEmpty)
      }
    }
  }

  @Test func ignoresStaleEventsAndClosesEmptyWindowsOnce() throws {
    var control = try opened()
    for stale in [
      Header(window: 42, generation: 6, display: 19),
      Header(window: 42, generation: 7, display: 20),
      Header(window: 43, generation: 7, display: 19),
    ] {
      for reply: VirtualDeviceReply in [
        .top(stale, package: "p", activity: "a"), .empty(stale), .stopped(stale),
        .blocked(stale, package: "p", activity: "a", ticket: "old"),
      ] {
        let effects = try control.receive(reply)
        #expect(effects.events.isEmpty && effects.frames.isEmpty)
      }
    }
    let empty = try control.receive(.empty(header))
    #expect(empty.events == [.empty(id)])
    try #require(empty.frames.count == 1)
    try checkFrame(
      empty.frames[0],
      [
        "v": 1, "op": "vdm.close", "request": 2, "window": 42, "generation": 7,
      ])
    #expect(try control.receive(.empty(header)).frames.isEmpty)
    #expect(throws: VirtualDeviceError.busy) { try control.send(.close, to: id) }
    #expect(
      try control.receive(.success(request: 2, window: header)).events == [
        .retire(id), .closed(id),
      ])
    #expect(try control.receive(.stopped(header)).events.isEmpty)
  }

  @Test(arguments: [true, false])
  func emptyDuringResizeClosesTheSurvivingGeneration(success: Bool) throws {
    var control = try opened()
    _ = try control.send(.resize(larger), to: id)
    #expect(try control.receive(.empty(header)).frames.isEmpty)
    let current = success ? Header(window: 42, generation: 8, display: 19) : header
    let reply = try control.receive(
      success ? .success(request: 2, window: current) : .rejected(request: 2))
    #expect(reply.events == (success ? [.retire(id)] : [.rejected(id, .resize)]))
    try #require(reply.frames.count == 1)
    try checkFrame(
      reply.frames[0],
      [
        "v": 1, "op": "vdm.close", "request": 3, "window": 42, "generation": current.generation,
      ])
    #expect(try control.receive(.empty(current)).frames.isEmpty)
    let closed = try control.receive(.success(request: 3, window: current))
    let final = VirtualWindowID(session: session, window: 42, generation: current.generation)
    #expect(closed.events == (success ? [.closed(final)] : [.retire(id), .closed(id)]))
    #expect(control.disconnect() == [.disconnected])
  }

  @Test func rejectedCloseReleasesHeldInputOnAnEmptyDisplay() throws {
    var control = try opened()
    _ = try control.send(.key(.down, keyCode: 29), to: id)
    _ = try control.send(.touch(.down, pointer: 0, x: 12, y: 34), to: id)
    for request: Int64 in 2...3 {
      _ = try control.receive(.success(request: request, window: header))
    }
    let empty = try control.receive(.empty(header))
    #expect(empty.events == [.empty(id)])
    try #require(empty.frames.count == 1)
    try checkFrame(
      empty.frames[0], ["v": 1, "op": "vdm.close", "request": 4, "window": 42, "generation": 7])
    let reply = try control.receive(.rejected(request: 4))
    #expect(reply.events == [.rejected(id, .close)])
    try #require(reply.frames.count == 2)
    try checkFrame(
      reply.frames[0],
      [
        "v": 1, "op": "vdm.key", "request": 5, "window": 42, "generation": 7,
        "action": "up", "keyCode": 29,
      ])
    try checkFrame(
      reply.frames[1],
      [
        "v": 1, "op": "vdm.touch", "request": 6, "window": 42, "generation": 7,
        "action": "cancel", "pointer": 0, "x": 12, "y": 34,
      ])
    #expect(try control.send(.releaseInput, to: id).isEmpty)
    for request: Int64 in 5...6 {
      _ = try control.receive(.success(request: request, window: header))
    }
    #expect(try control.receive(.empty(header)).frames.isEmpty)
    #expect(try control.send(.releaseInput, to: id).isEmpty)
  }

  @Test func staleDismissalsAndDuplicateEmptyEventsDoNotRetryCommands() throws {
    var control = try opened()
    _ = try control.receive(.blocked(header, package: "app", activity: "A", ticket: "token"))
    _ = try control.receive(.stopped(header))
    #expect(try control.receive(.rejected(request: 2)).events.isEmpty)

    control = try opened()
    _ = try control.receive(.empty(header))
    #expect(try control.receive(.rejected(request: 2)).events == [.rejected(id, .close)])
    #expect(try control.receive(.empty(header)).frames.isEmpty)
    #expect(try control.send(.close, to: id).count == 1)
  }

  @Test func stoppedDiscardsOutstandingInputWithoutClosingAReplacement() throws {
    var control = try opened()
    _ = try control.send(.key(.down, keyCode: 4), to: id)
    let stopped = try control.receive(.stopped(header))
    #expect(stopped.frames.isEmpty)
    #expect(stopped.events == [.retire(id), .stopped(id)])
    _ = try control.open(window: 42, package: "new", geometry: size, ime: .local)
    #expect(try control.receive(.rejected(request: 2)).events.isEmpty)
    let next = VirtualWindowID(session: session, window: 42, generation: 8)
    let newHeader = Header(window: 42, generation: 8, display: 19)
    let reopened = try control.receive(.success(request: 3, window: newHeader))
    #expect(reopened.events == [.bind(next, geometry: size, display: 19)])
    #expect(try control.receive(.empty(header)).frames.isEmpty)
    #expect(throws: VirtualDeviceError.staleWindow) { try control.send(.bound, to: id) }
    _ = try control.send(.bound, to: next)
    #expect(try control.send(.releaseInput, to: next).isEmpty)
  }

  @Test func invalidRepliesCannotAcknowledgeAnotherCommand() throws {
    for reply: VirtualDeviceReply in [
      .ready(session: session, association: 12, device: 3), .pending, .rejected(request: 3),
      .success(request: 2, window: nil), .success(request: 1, window: header),
      .success(request: 2, window: Header(window: 43, generation: 7, display: 19)),
      .success(request: 2, window: Header(window: 42, generation: 8, display: 19)),
      .success(request: 2, window: Header(window: 42, generation: 7, display: 20)),
    ] {
      var control = try opened()
      _ = try control.send(.key(.down, keyCode: 4), to: id)
      _ = try control.send(.key(.up, keyCode: 4), to: id)
      #expect(throws: VirtualDeviceError.invalidReply) { try control.receive(reply) }
    }
    var control = try opened()
    _ = try control.send(.resize(larger), to: id)
    #expect(throws: VirtualDeviceError.invalidReply) {
      try control.receive(.success(request: 2, window: header))
    }
  }

  @Test func disconnectInvalidatesTheSessionEvenWithPendingWork() throws {
    var control = try opened()
    _ = try control.send(.touch(.down, pointer: 1, x: 1, y: 1), to: id)
    _ = try control.open(window: 0, package: "two", geometry: size, ime: .local)
    #expect(control.disconnect() == [.retire(id), .disconnected])
    #expect(control.disconnect().isEmpty)
    #expect(throws: VirtualDeviceError.notReady) { try control.send(.bound, to: id) }
    #expect(throws: VirtualDeviceError.disconnected) {
      try control.receive(.ready(session: UUID(), association: 12, device: 4))
    }
  }
}
