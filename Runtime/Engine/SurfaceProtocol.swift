import Foundation

// Surface frames, protocol version 1.
//
// Commands go to the engine on a window's control connection. Each one gets
// `ok` or `error <reason>`:
//   surface-enable 1 <window> <session>
//   surface-accept 1 <window> <generation> <pool>
//   surface-release 1 <window> <generation> <pool> <sequence> <slot>
//   surface-refresh 1 <window> <generation> <pool>
//   surface-fallback 1 <window> <generation> <pool>
// Events come from the engine on the subscribed connection:
//   surfaces 1 <window> <generation> <pool> <producer pid> <width> <height> <bytes per row>
//   surface 1 <window> <generation> <pool> <sequence> <slot>
//
// `window` is the display index, 0 to 15. Display 0 is Android System, and the
// manager process holds its lease like any launcher holds its own. The consumer
// ignores events of another version, whatever else is on the line.
//
// The producer is the engine. Tests/SurfaceProbe has a stand-in that obeys rules
// 1 to 19 and cites them by number. Its consumer never hides.
//
// Identity and handoff
//  1. Every session and pool ID is a UUID in the 36 character uppercase form.
//     A line with any other spelling is malformed and ends the subscription.
//  2. The pool ID is new and random for each offer, across resizes and reboots.
//  3. The process that listens on the control socket also sends the surfaces,
//     and its process ID is in the offer.
//  4. The producer reads the peer's audit token from the control connection
//     while it handles `surface-enable`, and never looks it up again later.
//  5. The service `org.local.emulatte.frames.1.<euid>.<session>.<pool>` is
//     registered before the offer is sent. It closes after one handoff.
//  6. The handoff waits on a thread that neither renders nor reads commands. It
//     ignores messages from anyone but the peer, and gives surfaces only to a
//     peer that holds the lock on `Displays/<window>.lock` for this session.
//  7. An offer goes only to a window that sent `surface-enable`, and no event
//     has a higher version than that command had.
//
// Surfaces and pixels
//  8. A pool is three different IOSurfaces without planes, in the format 'BGRA'
//     at 4 bytes per pixel, with exactly the announced width, height and bytes
//     per row. Rows are aligned as Metal requires and no surface is purgeable.
//  9. The first row is the top of the picture. Colors are encoded as sRGB.
// 10. Every pixel has an alpha of 255. The consumer writes 255 itself, so a
//     mistake here does not show. Engine tests have to check it.
//
// Leases
// 11. No `surface` event is sent before the `surface-accept` for its pool.
// 12. A frame is published only after the GPU has finished writing its slot.
// 13. Publishing lends the slot to the consumer. The producer does not write to
//     that slot or publish it again until `surface-release` names the same
//     pool, sequence and slot.
// 14. Sequences start at 1 or higher and only go up within a pool.
// 15. With all three slots lent, the producer drops the frame or waits for a
//     release. Other windows carry on.
// 16. After `surface-refresh` the producer publishes the current picture again,
//     in a free slot and with a higher sequence. Many of them cost at most one
//     copy for each free slot. A consumer never answers a `surface` event with
//     one, or the two would go on for ever.
//
// Retirement
// 17. A pool retires when a newer one for its window is accepted, on
//     `surface-fallback`, or when the control connection that enabled it closes.
//     The producer then reclaims every slot, including the lent ones.
// 18. Release, refresh and fallback for a retired pool get `ok` and change
//     nothing, however often they come. They never affect a newer pool.
// 19. After `surface-fallback` for the current pool, or for an offer it never
//     accepted, the window gets its frames from the shared memory ring. The
//     producer announces it with a fresh `frames` layout.
//
// Hidden windows and withdrawn offers
// 20. A window is hidden while its process has no event stream that names its
//     display. The producer then copies nothing, publishes nothing and offers
//     nothing, and `surface-refresh` waits. An accepted pool stays, with every
//     slot that is lent. A copy that ends after the window hid is not
//     published, and its slot stays the producer's.
// 21. When its process opens a stream for the display, the producer first
//     repeats an open offer and the `surface` event of every lent slot, oldest
//     first, because the last stream may have closed with them unread. A repeat
//     is the same lease, and a consumer ignores one it has seen. Then the
//     producer publishes the current picture in the same pool, changed or not,
//     as soon as a slot is free. It makes a new offer only if the pool ended
//     meanwhile, as when the display changed size. A stream that ends gives no
//     slot back, because the consumer may still read it. Only rule 17 does.
// 22. From `surface-accept` until the pool ends, the producer sends the window's
//     process no `frames` line for that display, also not on a new stream. One
//     that comes means the pool ended, unless it was on its way before the
//     accept. So a consumer that leaves a pool for a ring always sends
//     `surface-fallback` for that pool. If it had ended, that changes nothing.
// 23. A `frames` line withdraws every offer that came before it and was not
//     accepted. The producer then makes a new one. Commands for a withdrawn
//     offer never affect a newer one.

// Bootstrap names and lease records compare bytes, so the parser rejects every
// spelling but the one that `UUID.uuidString` prints. That makes the text on
// the wire and the text in the service name the same.
extension UUID {
  fileprivate init?(canonical text: Substring) {
    self.init(uuidString: String(text))
    guard uuidString == text else { return nil }
  }
}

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

  /// The bootstrap name where the producer hands over this pool's surfaces.
  package func service(session: UUID) -> String {
    "org.local.emulatte.frames.1.\(geteuid()).\(session.uuidString).\(pool.uuidString)"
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
  /// Every window reads the same event stream, so one window's newer protocol
  /// must not end the subscription of the others. Such a line may have any shape.
  static func surfaceEvent(_ fields: [Substring], line: String) -> EngineEvent? {
    guard fields.count > 1, let version = UInt32(fields[1]) else { return nil }
    guard version == 1 else { return .other(line) }
    guard fields.count == (fields.first == "surfaces" ? 8 : 7), fields[1] == "1",
      let window = UInt64(fields[2]),
      let generation = UInt32(fields[3]), let pool = UUID(canonical: fields[4])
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
