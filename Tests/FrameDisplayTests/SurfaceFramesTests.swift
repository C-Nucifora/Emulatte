import AppKit
import EngineClient
import FrameMemory
import IOSurface
import Metal
import Synchronization
import Testing

@testable import FrameDisplay

@Suite("Private surface pool", .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct SurfaceFramesTests {
  private let device = MTLCreateSystemDefaultDevice()!

  private func offer(generation: UInt32 = 1) -> EngineSurfacePool {
    EngineSurfacePool(
      id: SurfaceGeneration(window: 1 << 48, generation: generation, pool: UUID()),
      producer: getpid(), width: 64, height: 64, bytesPerRow: 256)
  }

  private func surfaces() -> [IOSurface] {
    (0..<3).map { _ in
      IOSurface(properties: [
        .width: 64, .height: 64, .bytesPerElement: 4, .bytesPerRow: 256,
        .pixelFormat: 0x4247_5241,
      ])!
    }
  }

  private final class Log: Sendable {
    private let storage = Mutex<[SurfaceCommand]>([])
    var commands: [SurfaceCommand] { storage.withLock { $0 } }
    func append(_ command: SurfaceCommand) { storage.withLock { $0.append(command) } }
  }

  private func pool(_ offer: EngineSurfacePool, _ log: Log) throws -> SurfaceFrames {
    try SurfaceFrames(offer, handles: surfaces() as CFArray, device: device, send: log.append)
  }

  @Test func requiresThreeDistinctMatchingHandles() throws {
    let slots = surfaces()
    for handles in [Array(slots.prefix(2)), [slots[0], slots[0], slots[2]]] {
      #expect(throws: FrameDisplayError.invalidLayout) {
        try SurfaceFrames(offer(), handles: handles as CFArray, device: device) { _ in }
      }
    }
    let wrongStride = EngineSurfacePool(
      id: offer().id, producer: getpid(), width: 64, height: 64, bytesPerRow: 512)
    #expect(throws: FrameDisplayError.invalidLayout) {
      try SurfaceFrames(wrongStride, handles: slots as CFArray, device: device) { _ in }
    }
  }

  @Test func returnedOnlyAfterGPUCompletionEvenAcrossRetirement() throws {
    let log = Log()
    let frames = try pool(offer(), log)
    let frame = EngineSurfaceFrame(id: frames.id, sequence: 10, slot: 1)
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let target = try #require(
      device.makeTexture(
        descriptor: .texture2DDescriptor(
          pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)))
    #expect(frames.publish(frame))
    #expect(frames.encode(to: target, commands: commands))
    #expect(!frames.publish(frame))
    frames.discardPending(retiring: true)
    #expect(log.commands.isEmpty)
    commands.commit()
    commands.waitUntilCompleted()
    #expect(commands.status == .completed)
    #expect(log.commands == [.release(frame)])
    #expect(!frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 11, slot: 0)))
  }

  @Test func coalescesUnreadAndRejectsOlderOrDuplicateLeases() throws {
    let log = Log()
    let frames = try pool(offer(), log)
    let first = EngineSurfaceFrame(id: frames.id, sequence: 10, slot: 0)
    let newest = EngineSurfaceFrame(id: frames.id, sequence: 12, slot: 2)
    let late = EngineSurfaceFrame(id: frames.id, sequence: 11, slot: 1)
    #expect(frames.publish(first))
    #expect(frames.publish(newest))
    #expect(!frames.publish(late))
    #expect(!frames.publish(first))
    #expect(!frames.publish(newest))
    #expect(log.commands == [.release(first), .release(late)])
    frames.discardPending(retiring: false)
    frames.refresh()
    #expect(!frames.hasFrame)
    #expect(log.commands.last == .release(newest))
    #expect(!frames.publish(newest))
    #expect(frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 13, slot: 0)))
  }

  @Test func reusingAnOutstandingSlotRetiresThePool() throws {
    let log = Log()
    let frames = try pool(offer(), log)
    let first = EngineSurfaceFrame(id: frames.id, sequence: 1, slot: 1)
    #expect(frames.publish(first))
    #expect(!frames.publish(EngineSurfaceFrame(id: frames.id, sequence: 2, slot: 1)))
    #expect(!frames.hasFrame)
    #expect(log.commands == [.release(first), .fallback(frames.id)])
  }

  @MainActor @Test func hiddenViewReplacesPoolsAndIgnoresOldCallbacks() throws {
    let view = FrameDisplayView(frame: .zero)
    let log = Log()
    let first = try pool(offer(), log)
    let resized = try pool(offer(generation: 2), log)
    let rebooted = try pool(offer(), log)
    let old = EngineSurfaceFrame(id: first.id, sequence: 99, slot: 1)
    view.install(first)
    view.signalNewFrame(old)
    #expect(first.hasFrame)
    view.install(resized)
    #expect(log.commands == [.release(old)])
    view.install(rebooted)
    view.fallback(from: resized.id)
    view.signalNewFrame(old)
    #expect(view.presenter?.source.pool === rebooted)
    #expect(!rebooted.hasFrame)
    let current = EngineSurfaceFrame(id: rebooted.id, sequence: 1, slot: 0)
    view.signalNewFrame(current)
    #expect(rebooted.hasFrame)
    view.blank()
    #expect(!rebooted.hasFrame)
    #expect(log.commands.last == .release(current))
    view.releaseLayout()
    #expect(view.presenter == nil)
  }

  @MainActor @Test func fallbackKeepsTheMappedRing() throws {
    let view = FrameDisplayView(frame: .zero)
    let frames = try pool(offer(), Log())
    try withFrameMemory(frames.layout) { name, _ in
      try view.map(sharedMemoryName: name, layout: frames.layout)
      guard case .ring(let original) = view.presenter?.source else {
        Issue.record("The ring should be the default")
        return
      }
      view.install(frames)
      #expect(view.presenter?.source.pool === frames)
      view.fallback(from: frames.id)
      guard case .ring(let restored) = view.presenter?.source else {
        Issue.record("Missing ring after fallback")
        return
      }
      #expect(original === restored)
    }
  }

  @Test func brokerRequiresLiveSessionLeaseAndExpectedProducer() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
    try files.createDirectory(
      at: folder.appending(path: "Displays"), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: folder) }
    let session = UUID().uuidString
    let owner = Array("\(session):\(getpid())".utf8)
    let lock = open(folder.appending(path: "Displays/77.lock").path, O_CREAT | O_RDWR, 0o600)
    try #require(lock >= 0)
    defer { close(lock) }
    try #require(write(lock, owner, owner.count) == owner.count)
    var sockets: [Int32] = [-1, -1]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    defer { for fd in sockets { close(fd) } }
    let slots = surfaces()
    func handoff(_ sessionID: String, producer: pid_t = getpid()) throws -> Bool {
      let port = player_broker_open(nil)
      try #require(port != 0)
      defer { player_broker_close(port) }
      let result = Mutex(false)
      let finished = DispatchSemaphore(value: 0)
      DispatchQueue.global().async {
        let handles = player_broker_request(port, producer)
        result.withLock { $0 = handles != nil }
        finished.signal()
      }
      let sent = player_broker_send(port, sockets[0], sessionID, folder.path, 77, slots as CFArray)
      finished.wait()
      return sent && result.withLock { $0 }
    }
    #expect(try !handoff(session))
    try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
    #expect(try !handoff(UUID().uuidString))
    #expect(try !handoff(session, producer: getppid()))
    #expect(try handoff(session))
    try #require(flock(lock, LOCK_UN) == 0)
    #expect(try !handoff(session))
  }
}
