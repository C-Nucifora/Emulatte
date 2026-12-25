import EngineClient
import Foundation
import FrameMemory
import FrameMemoryTestSupport
import IOSurface
import Synchronization

/// Runs the blocking side of one handoff on its own thread.
private final class Handoff: @unchecked Sendable {
  private let finished = DispatchSemaphore(value: 0)
  private let sent = Mutex(false)

  init(
    port: mach_port_t, peer: audit_token_t, session: UUID, window: UInt64, surfaces: [IOSurface]
  ) {
    struct Surfaces: @unchecked Sendable { let array: CFArray }
    let surfaces = Surfaces(array: surfaces as CFArray)
    Thread.detachNewThread { [self] in
      let result = player_broker_send(
        port, peer, session.uuidString, ".", window, surfaces.array, PLAYER_BROKER_TIMEOUT_MS)
      sent.withLock { $0 = result }
      finished.signal()
    }
  }

  var isWaiting: Bool {
    guard finished.wait(timeout: .now()) == .success else { return true }
    finished.signal()
    return false
  }

  func wait() -> Bool {
    finished.wait()
    return sent.withLock { $0 }
  }
}

/// Stands in for the engine with one consumer process. The numbers are the
/// producer requirements in SurfaceProtocol.swift.
final class Producer {
  enum Mode: String {
    case measure = "consumer"
    case check = "check-consumer"
    case window = "window-consumer"
  }

  private let mode: Mode
  private let session: UUID
  private var peer = audit_token_t()
  private let gpu: Pattern
  private let window: Int
  private var pool: Pattern.Pool
  private var previous: SurfaceGeneration?
  private let process = Process()
  private let output = Pipe()
  private let control: UnsafeMutablePointer<FILE>
  private let events: Int32
  private var leases = [Int: EngineSurfaceFrame]()
  private var sequence: UInt64 = 0
  private var isAccepted = false
  private var isRetired = false
  private var isRefreshNeeded = false
  private var ring: String?

  /// True once the consumer has returned every slot.
  var isIdle: Bool { leases.isEmpty }

  init(
    listener: Int32, gpu: Pattern, session: UUID, window: Int, executable: URL, mode: Mode
  ) throws {
    self.mode = mode
    self.session = session
    self.gpu = gpu
    self.window = window
    pool =
      mode == .window
      ? Pattern.Pool(device: gpu.device, window: UInt64(window), width: 640, height: 400)
      : Pattern.Pool(device: gpu.device, window: UInt64(window))  // 2, 8
    process.executableURL = executable
    process.arguments = [mode.rawValue, session.uuidString, "\(window)"]
    process.standardOutput = output
    try process.run()
    let connection = accept(listener, nil, nil)
    precondition(connection >= 0)
    control = fdopen(connection, "r")!
    events = accept(listener, nil, nil)
    precondition(events >= 0)
    let subscriber = fdopen(dup(events), "r")!
    precondition(Self.line(from: subscriber) == "subscribe")
    fclose(subscriber)
    send("ok")

    // 7. Nothing is offered before this command.
    let enable = try SurfaceCommand.enable(window: UInt64(window), session: session).encoded()
    precondition(Self.line(from: control) == enable)
    precondition(player_broker_peer(connection, &peer))  // 4
    reply("ok")

    try offer(intruder: mode == .check ? executable : nil)
  }

  private func offer(intruder executable: URL? = nil) throws {
    let service = pool.offer.id.service(session: session)  // 1
    let port = player_broker_open(service)  // 5
    precondition(port != 0, "Cannot register \(service)")
    defer { player_broker_close(port) }
    let handoff = Handoff(  // 3, 6
      port: port, peer: peer, session: session, window: UInt64(window), surfaces: pool.surfaces)
    if let executable {
      // Another process of this user finds the service first and gets nothing.
      let intruder = Process()
      intruder.executableURL = executable
      intruder.arguments = ["intruder", service]
      try intruder.run()
      intruder.waitUntilExit()
      precondition(intruder.terminationStatus == 0)
      precondition(handoff.isWaiting, "The producer answered an intruder")
    }
    send(pool.offer.line)
    precondition(handoff.wait(), "The handoff failed")
    try serve { isAccepted }
    precondition(isAccepted)
  }

  deinit {
    fclose(control)
    close(events)
    if let ring { shm_unlink(ring) }
  }

  /// The window requests each change from its first-frame callback. A release
  /// alone only means the GPU has finished reading a slot.
  func checkWindow() throws {
    windowTrace("first pool accepted")
    precondition(publish())
    try serve(waitingFor: "display \(window) 480 480 60") { isIdle }
    precondition(!isRetired)
    windowTrace("first pool drained")
    previous = pool.offer.id
    pool = Pattern.Pool(
      device: gpu.device, window: UInt64(window), generation: 2, width: 480, height: 480)
    sequence = 0
    isAccepted = false
    try offer()
    windowTrace("replacement pool accepted")
    precondition(publish())
    try serve(waitingFor: "display \(window) off") { isIdle }
    precondition(!isRetired)
    windowTrace("replacement pool drained")
    endFrames()
    try serve { false }
    requireCleanExit()
  }

  /// Draws and publishes a frame, or drops it if no slot may be written.
  @discardableResult
  func publish() -> Bool {
    guard isAccepted, !isRetired else { return false }  // 11
    let next = Int(sequence % 3)
    guard let slot = [next, (next + 1) % 3, (next + 2) % 3].first(where: { leases[$0] == nil })
    else { return false }  // 13, 15
    sequence += 1  // 14
    let frame = EngineSurfaceFrame(id: pool.offer.id, sequence: sequence, slot: slot)
    gpu.render(frame, in: pool)  // 9, 10, 12. Returns when the GPU is done.
    leases[slot] = frame
    send(frame.line)
    return true
  }

  /// Keep serving refreshes and releases until the requested command has
  /// arrived and `isDone` holds, or the consumer goes away.
  func serve(waitingFor command: String? = nil, until isDone: () -> Bool) throws {
    var waiting = command
    while waiting != nil || !isDone() {
      guard let line = Self.line(from: control) else { return retire() }  // 17
      if line == waiting {
        waiting = nil
        reply("ok")
        continue
      }
      let isKnown = try handle(line)
      reply(isKnown ? "ok" : "error unexpected command")
      precondition(isKnown, "Unexpected command: \(line)")
      if waiting != nil, isIdle {
        // Keep the synthetic 60 Hz display changing until the window reports
        // presentation. Releasing the slot only confirms that Metal read it.
        usleep(1_000_000 / 60)
        precondition(publish())
        isRefreshNeeded = false
      } else if isRefreshNeeded, publish() {
        isRefreshNeeded = false  // 16
      }
    }
  }

  private func handle(_ line: String) throws -> Bool {
    let id = pool.offer.id
    let refresh = try SurfaceCommand.refresh(id).encoded()
    // The old pool has drained. Late acknowledgements and refresh requests
    // must not release or publish anything in its replacement (rule 18).
    if let retired = isRetired ? id : previous {
      let old = try SurfaceCommand.refresh(retired).encoded()
      let fallback = try SurfaceCommand.fallback(retired).encoded()
      let release = "surface-release" + old.dropFirst("surface-refresh".count) + " "
      if line == fallback, mode == .window, !isAccepted {
        preconditionFailure("Window abandoned its active pool during handoff")
      }
      if line == old || line == fallback || line.hasPrefix(release) {
        return true
      }
      if isRetired { return false }
    }
    let accept = try SurfaceCommand.accept(id).encoded()
    let fallback = try SurfaceCommand.fallback(id).encoded()
    switch line {
    case accept:
      guard !isAccepted else { return false }
      isAccepted = true
    case refresh:
      guard isAccepted else { return false }
      isRefreshNeeded = true
    case fallback:
      precondition(mode != .window, "Window fell back to the shared memory ring")
      retire()
      startRing()
    default:
      let lease = try leases.values.first { try SurfaceCommand.release($0).encoded() == line }
      guard let lease else { return false }
      leases[lease.slot] = nil
    }
    return true
  }

  private func retire() {
    isRetired = true
    leases = [:]
  }

  /// 19. One frame in a new shared memory ring: a 16 KiB header, then three
  /// slots that start on 16 KiB boundaries.
  private func startRing() {
    let page = 16384
    let width = pool.offer.width
    let height = pool.offer.height
    let slot = (width * height * 4 + page - 1) / page * page
    let name = "/\(UUID().uuidString.prefix(30))"
    let descriptor = player_create_test_frames(name)
    precondition(descriptor >= 0 && ftruncate(descriptor, off_t(page + 3 * slot)) == 0)
    defer { close(descriptor) }
    let memory = mmap(nil, page + 3 * slot, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0)!
    precondition(memory != MAP_FAILED)
    defer { munmap(memory, page + 3 * slot) }
    let generation = pool.offer.id.generation + 1
    let header: [UInt32] = [
      0x464F_5641, 1, generation, UInt32(width), UInt32(height), UInt32(width * 4), 0, 3,
      UInt32(page), UInt32(slot),
    ]
    for (index, word) in header.enumerated() {
      memory.storeBytes(of: word.littleEndian, toByteOffset: 4 * index, as: UInt32.self)
    }
    memset(memory + page + slot, 0xFF, width * height * 4)
    memory.storeBytes(of: UInt64(1).littleEndian, toByteOffset: 48, as: UInt64.self)
    ring = name
    send("frames \(window) \(generation) \(width) \(height) \(width * 4) 0 shm:\(name)")
    send("frame \(window) 1")
  }

  /// Tells the consumer that no more frames will follow.
  func endFrames() { send("paused") }

  func requireCleanExit() {
    process.waitUntilExit()
    precondition(process.terminationStatus == 0)
  }

  /// Ends the measurement and returns the consumer's time and CPU per frame.
  func finish() -> [(Double, Double)] {
    endFrames()
    requireCleanExit()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map { line in
      let pair = line.split(separator: " ")
      return (Double(pair[0])!, Double(pair[1])!)
    }
  }

  private func send(_ line: String) { Self.write(line, to: events) }
  private func reply(_ line: String) { Self.write(line, to: fileno(control)) }

  /// A consumer that is gone shows up as the end of its control connection.
  private static func write(_ line: String, to descriptor: Int32) {
    let bytes = Array("\(line)\n".utf8)
    var sent = 0
    while sent < bytes.count {
      let count = bytes.withUnsafeBytes {
        Darwin.write(descriptor, $0.baseAddress! + sent, $0.count - sent)
      }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { return }
      sent += count
    }
  }

  private static func line(from file: UnsafeMutablePointer<FILE>) -> String? {
    var length = 0
    guard let bytes = fgetln(file, &length) else { return nil }
    let line = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
    return line.hasSuffix("\n") ? String(line.dropLast()) : line
  }
}
