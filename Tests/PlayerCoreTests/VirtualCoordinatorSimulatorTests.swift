import Foundation
import Testing
import TestSupport

@testable import PlayerCore

#if os(Linux)
  import Glibc
  import Synchronization

  // GuestSocket uses Darwin's peer checks. Only replace its byte stream on Linux.
  private final class SimulatorSocket: VirtualDeviceSocket, VirtualFrameSocket {
    private let descriptor: Int32
    private let cancelled = Mutex(false)
    var isCancelled: Bool { cancelled.withLock { $0 } }

    // Like GuestSocket, this only fails once it connects.
    init() {
      descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
    }

    deinit { Glibc.close(descriptor) }

    func cancel() {
      cancelled.withLock { $0 = true }
      shutdown(descriptor, Int32(SHUT_RDWR))
    }

    func connect(path: String) throws {
      var address = sockaddr_un()
      let bytes = Array(path.utf8)
      guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        throw POSIXError(.ENAMETOOLONG)
      }
      address.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
      let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
      try write(Data("CONNECT 5701\n".utf8))
      guard try read(8) == Data("OK 1024\n".utf8) else { throw VirtualDeviceError.invalidReply }
    }

    func read(_ size: Int) throws -> Data {
      var data = Data(count: size)
      try data.withUnsafeMutableBytes { bytes in
        var offset = 0
        while offset < size {
          if isCancelled { throw CancellationError() }
          let count = recv(descriptor, bytes.baseAddress! + offset, size - offset, 0)
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw POSIXError(.ECONNRESET) }
          offset += count
        }
      }
      return data
    }

    func write(_ data: Data) throws {
      try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
          if isCancelled { throw CancellationError() }
          let count = send(
            descriptor, bytes.baseAddress! + offset, bytes.count - offset, Int32(MSG_NOSIGNAL))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw POSIXError(.EPIPE) }
          offset += count
        }
      }
    }
  }
#else
  private typealias SimulatorSocket = GuestSocket
#endif

@Suite("Virtual window coordinator with the acceptance simulator", .timeLimit(.minutes(1)))
struct VirtualCoordinatorSimulatorTests {
  @Test(arguments: [false, true], [false, true])
  func twoWindowsKeepTheirOwnPlacementAndInput(endBeforeReply: Bool, endByEOF: Bool) async throws {
    try await withTemporaryFolder { runtime in
      let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      let simulator = Process()
      simulator.executableURL = URL(filePath: "/usr/bin/env")
      simulator.currentDirectoryURL = runtime
      simulator.arguments = [
        "python3", "-I", "-B", "-c",
        """
        import sys
        from collections import Counter
        from unittest.mock import patch
        sys.path.insert(0, sys.argv[1])
        from sim import Simulator, vdm

        # Observe both directions without synthesizing replies or frame data.
        sent, released, commands = [], [], []
        write, receive = vdm.Session.write, vdm.receive
        def identity(message):
            return message["window"], message["generation"], message["sequence"]
        def record_write(peer, **fields):
            if fields.get("event") == "FRAME":
                sent.append(identity(fields))
            write(peer, **fields)
        def record_read(stream):
            message = receive(stream)
            if message["op"] == "vdm.release":
                released.append(identity(message))
            else:
                commands.append(message)
            return message

        with patch.object(vdm.Session, "write", record_write), patch.object(vdm, "receive", record_read):
            with Simulator(".", vdm=True) as sim:
                sim.vdm.faults["end_before_ack"] = sys.argv[2] == "1"
                sim.vdm.launchers[vdm.SETTINGS] = "com.android.settings.Settings"
                print(".", end="", flush=True)
                if sys.stdin.readline():
                    sim.vdm.session.stop()
                    sys.stdin.readline()
        assert sim.operations == ["vdm.session"] + ["vdm.frames"] * 3, sim.operations
        assert not sim.vdm.session.windows and not sim.vdm.session.frames
        assert Counter(sent) == Counter(released), (sent, released)
        assert all(c["op"] != "vdm.replay" for c in commands)
        # The two launches can race. The control session still assigns consecutive
        # requests, and each release must match the input that this test pressed.
        for number, command in enumerate(commands, 1):
            expected = dict(v=1, request=number)
            if command["op"] == "vdm.touch":
                expected.update(pointer=0, x=1, y=1)
            elif command["op"] == "vdm.key":
                expected.update(keyCode=29)
            for field, value in expected.items():
                assert type(command.get(field)) is int and command[field] == value, (field, command)
        inputs = [(c["window"], c["generation"], c["op"], c.get("action"))
                  for c in commands if c["op"] not in ("vdm.open", "vdm.launch")]
        assert inputs == [
            (17, 1, "vdm.key", "down"), (23, 2, "vdm.touch", "down"),
            (17, 1, "vdm.key", "up"), (17, 1, "vdm.touch", "down"),
            (17, 1, "vdm.touch", "cancel"), (17, 1, "vdm.resize", None),
            (23, 2, "vdm.touch", "up"),
            (17, 3, "vdm.touch", "down"), (17, 3, "vdm.touch", "cancel"),
            (17, 3, "vdm.close", None),
            (23, 2, "vdm.touch", "down"), (23, 2, "vdm.touch", "cancel"),
            (23, 2, "vdm.close", None),
        ], inputs
        """,
        tests.appending(path: "Acceptance").path, endBeforeReply ? "1" : "0",
      ]
      try await withVirtualSimulator(simulator) { input in
        try await exercise(runtime, endByEOF: endByEOF, input: input)
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: runtime.path).isEmpty)
    }
  }

  private enum Step: Equatable, Sendable {
    case control(VirtualDeviceEvent)
    case blank(VirtualWindowID)
    case picture(VirtualWindowID, width: Int, height: Int, red: UInt8)
  }

  @MainActor
  private func exercise(_ runtime: URL, endByEOF: Bool, input: FileHandle) async throws {
    let path = runtime.appending(path: "vsock.sock").path
    let control = VirtualDeviceControl(
      path: path, features: { ["vdm"] }, makeSocket: { SimulatorSocket() })
    let coordinator = VirtualWindowCoordinator(control: control, path: path) { _ in
      SimulatorSocket()
    }
    let (steps, sink) = AsyncStream.makeStream(of: Step.self)
    let session = Task {
      defer { sink.finish() }
      try await coordinator.run { event in
        switch event {
        case .control(let reply):
          switch reply {
          case .bind(let id, _, _), .launched(let id), .top(let id, _, _):
            #expect(!coordinator.acceptsInput(for: id))
          default: break
          }
          sink.yield(.control(reply))
        case .blank(let id):
          #expect(!coordinator.acceptsInput(for: id))
          sink.yield(.blank(id))
        case .present(let frame):
          #expect(frame.bgra.prefix(4) != frame.bgra.suffix(4))
          sink.yield(
            .picture(frame.id, width: frame.width, height: frame.height, red: frame.bgra[2]))
        case .failed(let id, let reason):
          Issue.record("Window \(id) failed with \(reason)")
          sink.finish()
        }
      }
    }
    defer { session.cancel() }
    var iterator = steps.makeAsyncIterator()
    // The two frame readers can interleave. Preserve the order within each window.
    func expect(_ first: [Step], _ second: [Step] = []) async throws {
      var a = first[...]
      var b = second[...]
      while !a.isEmpty || !b.isEmpty {
        let step = try #require(await iterator.next(isolation: MainActor.shared))
        if a.first == step {
          a.removeFirst()
        } else {
          try #require(
            b.first == step,
            "Expected \(String(describing: a.first)) or \(String(describing: b.first))")
          b.removeFirst()
        }
      }
    }

    try await expect([.control(.pending)])
    guard case .control(.ready(let uuid, 12, 1)) = await iterator.next(isolation: MainActor.shared)
    else {
      Issue.record("Missing virtual device session")
      return
    }
    let settings = VirtualWindowID(session: uuid, window: 17, generation: 1)
    let notes = VirtualWindowID(session: uuid, window: 23, generation: 2)
    let rotated = VirtualWindowID(session: uuid, window: 17, generation: 3)
    let portrait = VirtualWindowGeometry(width: 3, height: 5, density: 240)
    let landscape = VirtualWindowGeometry(width: 5, height: 3, density: 240)
    let settingsPackage = "com.android.settings"
    let settingsActivity = "com.android.settings.Settings"
    let editor = "net.gsantner.markor"
    try coordinator.open(
      window: settings.window, package: settingsPackage, activity: settingsActivity,
      geometry: portrait, ime: .hide)
    try coordinator.open(
      window: notes.window, package: editor, activity: editor + ".Main", geometry: landscape,
      ime: .hide)
    try await expect(
      [
        .control(.bind(settings, geometry: portrait, display: 101)),
        .control(.launched(settings)),
        .control(.top(settings, package: settingsPackage, activity: settingsActivity)),
        .picture(settings, width: 3, height: 5, red: 40),
      ],
      [
        .control(.bind(notes, geometry: landscape, display: 102)),
        .control(.launched(notes)),
        .control(.top(notes, package: editor, activity: editor + ".Main")),
        .picture(notes, width: 5, height: 3, red: 40),
      ])

    let files = try FileManager.default.contentsOfDirectory(atPath: runtime.path)
    #expect(files.sorted() == ["control.sock", "vsock.sock"])
    let key = VirtualWindowCommand.key(.down, keyCode: 29)
    let touch = VirtualWindowCommand.touch(.down, pointer: 0, x: 1, y: 1)
    let foreign = VirtualWindowID(
      session: UUID(), window: settings.window, generation: settings.generation)
    #expect(throws: VirtualDeviceError.staleWindow) { try coordinator.send(key, to: foreign) }
    try coordinator.send(key, to: settings)
    #expect(throws: VirtualDeviceError.invalidArgument) {
      try coordinator.send(.key(.up, keyCode: 29), to: notes)
    }
    try coordinator.send(touch, to: notes)
    try coordinator.setFocused(false, for: settings)
    #expect(throws: VirtualDeviceError.notBound) { try coordinator.send(touch, to: settings) }
    #expect(coordinator.acceptsInput(for: notes))
    try await expect([.picture(settings, width: 3, height: 5, red: 80)])

    try coordinator.setFocused(true, for: settings)
    try coordinator.send(touch, to: settings)
    try coordinator.send(.resize(landscape), to: settings)
    #expect(!coordinator.acceptsInput(for: settings))
    try coordinator.send(.touch(.up, pointer: 0, x: 1, y: 1), to: notes)
    try await expect(
      [
        .control(.retire(settings)),
        .control(.bind(rotated, geometry: landscape, display: 101)),
        .picture(rotated, width: 5, height: 3, red: 120),
      ], [.picture(notes, width: 5, height: 3, red: 80)])
    #expect(throws: VirtualDeviceError.staleWindow) { try coordinator.send(key, to: settings) }

    for id in [rotated, notes] {
      try coordinator.send(touch, to: id)
      try coordinator.send(.close, to: id)
      #expect(!coordinator.acceptsInput(for: id))
      try await expect([.blank(id), .control(.retire(id)), .control(.closed(id))])
    }
    if endByEOF {
      try input.write(contentsOf: Data("\n".utf8))
    } else {
      session.cancel()
    }
    let result = try await bounded { @MainActor in await session.result }
    if endByEOF {
      #expect(throws: VirtualDeviceError.disconnected) { try result.get() }
    } else {
      #expect(throws: CancellationError.self) { try result.get() }
    }
    try await expect([.control(.disconnected)])
    #expect(await iterator.next(isolation: MainActor.shared) == nil)
  }
}
