import Foundation

/// A new random pool ID distinguishes boots, lease changes and reused generations.
public struct SurfaceGeneration: Equatable, Sendable {
  public let window: UInt64
  public let generation: UInt32
  public let pool: UUID

  public init(window: UInt64, generation: UInt32, pool: UUID) {
    self.window = window
    self.generation = generation
    self.pool = pool
  }

  fileprivate var fields: String { "1 \(window) \(generation) \(pool.uuidString)" }
}

/// Version 1 always offers three distinct, opaque BGRA8 surfaces.
public struct EngineSurfacePool: Equatable, Sendable {
  public let id: SurfaceGeneration
  public let producer: pid_t
  public let width: Int
  public let height: Int
  public let bytesPerRow: Int

  public init(id: SurfaceGeneration, producer: pid_t, width: Int, height: Int, bytesPerRow: Int) {
    self.id = id
    self.producer = producer
    self.width = width
    self.height = height
    self.bytesPerRow = bytesPerRow
  }

  package var line: String {
    "surfaces \(id.fields) \(producer) \(width) \(height) \(bytesPerRow)"
  }
}

/// Publication transfers a read lease. Unlike a ring wakeup it must never be coalesced.
public struct EngineSurfaceFrame: Equatable, Sendable {
  public let id: SurfaceGeneration
  public let sequence: UInt64
  public let slot: Int

  public init(id: SurfaceGeneration, sequence: UInt64, slot: Int) {
    self.id = id
    self.sequence = sequence
    self.slot = slot
  }

  package var line: String { "surface \(id.fields) \(sequence) \(slot)" }
}

public enum SurfaceCommand: Equatable, Sendable {
  case enable(window: UInt64, session: UUID)
  case accept(SurfaceGeneration)
  case release(EngineSurfaceFrame)
  case refresh(SurfaceGeneration)
  case fallback(SurfaceGeneration)

  package func encoded() throws(EngineError) -> String {
    switch self {
    case .enable(let window, let session):
      return "surface-enable 1 \(window) \(session.uuidString)"
    case .accept(let id):
      return "surface-accept \(id.fields)"
    case .refresh(let id):
      return "surface-refresh \(id.fields)"
    case .fallback(let id):
      return "surface-fallback \(id.fields)"
    case .release(let frame):
      guard frame.sequence > 0, (0..<3).contains(frame.slot) else {
        throw .invalidCommand("Invalid surface lease")
      }
      return "surface-release \(frame.id.fields) \(frame.sequence) \(frame.slot)"
    }
  }
}

extension EngineEvent {
  static func surfaceEvent(_ fields: [Substring]) -> EngineEvent? {
    guard fields.count == (fields.first == "surfaces" ? 8 : 7), fields[1] == "1",
      let window = UInt64(fields[2]),
      let generation = UInt32(fields[3]), let pool = UUID(uuidString: String(fields[4]))
    else { return nil }
    let id = SurfaceGeneration(window: window, generation: generation, pool: pool)
    if fields[0] == "surfaces" {
      // EngineEvent leaves everything after the seventh space intact.
      let tail = fields[7].split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
      guard tail.count == 2, let producer = pid_t(fields[5]), producer > 1,
        let width = UInt32(fields[6]), width > 0, let height = UInt32(tail[0]), height > 0,
        let stride = UInt32(tail[1]), Int(stride) >= Int(width) * 4
      else { return nil }
      return .surfacePool(
        EngineSurfacePool(
          id: id, producer: producer, width: Int(width), height: Int(height),
          bytesPerRow: Int(stride)))
    }
    guard let sequence = UInt64(fields[5]), sequence > 0,
      let slot = Int(fields[6]), (0..<3).contains(slot)
    else { return nil }
    return .surfaceFrame(EngineSurfaceFrame(id: id, sequence: sequence, slot: slot))
  }
}
