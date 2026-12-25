import Foundation
import Testing

@testable import EngineClient

@Suite("Surface protocol v1")
struct SurfaceProtocolTests {
  private let uuid = UUID(uuidString: "13519D1E-3988-4BAC-A4DD-C00199870EDB")!

  @Test func opaqueWindowAndLease() throws {
    let id = SurfaceGeneration(window: .max, generation: .max, pool: uuid)
    let offer = EngineSurfacePool(id: id, producer: 123, width: 63, height: 72, bytesPerRow: 256)
    let frame = EngineSurfaceFrame(id: id, sequence: .max, slot: 2)
    let fields = "1 18446744073709551615 4294967295 \(uuid.uuidString)"
    #expect(offer.line == "surfaces \(fields) 123 63 72 256")
    #expect(frame.line == "surface \(fields) 18446744073709551615 2")
    #expect(try EngineEvent(line: offer.line) == .surfacePool(offer))
    #expect(try EngineEvent(line: frame.line) == .surfaceFrame(frame))

    let commands: [(SurfaceCommand, String)] = [
      (.enable(window: 0, session: uuid), "surface-enable 1 0 \(uuid.uuidString)"),
      (.accept(id), "surface-accept \(fields)"),
      (.release(frame), "surface-release \(fields) 18446744073709551615 2"),
      (.refresh(id), "surface-refresh \(fields)"),
      (.fallback(id), "surface-fallback \(fields)"),
    ]
    for (command, line) in commands {
      #expect(try EngineCommand.surface(command).encoded() == line)
    }
  }

  @Test(arguments: [
    "surfaces", "surfaces x 0 1 ID 123 64 64 256", "surfaces -1", "surfaces 1 1 1 bad 123 64 64 256",
    "surfaces 1 0 1 ID 1 64 64 256", "surfaces 1 0 1 ID 123 0 64 256",
    "surfaces 1 0 1 ID 123 64 0 256", "surfaces 1 0 1 ID 123 64 64 255",
    "surfaces 1 0 1 ID 123 64 64", "surfaces 1 0 1 ID 123 64 64 256 0",
    "surface", "surface 1 -1 1 ID 1 1",
    "surface 1 18446744073709551616 1 ID 1 1", "surface 1 0 4294967296 ID 1 1",
    "surface 1 0 1 ID 0 0", "surface 1 0 1 ID 1 3", "surface 1 0 1 ID 1 -1",
    "surface 1 0 1 ID 1 1 ", "surface 1 0 1 ID 1", "surface 1 0 1 ID 1  1",
  ])
  func malformed(_ template: String) {
    let line = template.replacingOccurrences(of: "ID", with: uuid.uuidString)
    #expect(throws: EngineError.protocolViolation(line: line)) { try EngineEvent(line: line) }
  }

  @Test(arguments: [
    "surfaces 2 0 1 13519d1e-3988-4bac-a4dd-c00199870edb 123 64 64 256 p3", "surfaces 2",
    "surface 2 0 1 1 1", "surface 4294967295 anything at all",
  ])
  func ignoresOtherVersions(line: String) throws {
    #expect(try EngineEvent(line: line) == .other(line))
  }

  @Test func serviceNameKeepsTheIdentifiersFromTheWire() throws {
    let text = "13519D1E-3988-4BAC-A4DD-C00199870EDB"
    let session = UUID()
    let enable = try EngineCommand.surface(.enable(window: 3, session: session)).encoded()
    let wireSession = try #require(enable.split(separator: " ").last)
    let line = "surfaces 1 3 1 \(text) 123 64 64 256"
    guard case .surfacePool(let offer) = try EngineEvent(line: line) else {
      Issue.record("Not an offer")
      return
    }
    #expect(
      offer.id.service(session: session)
        == "org.local.emulatte.frames.1.\(geteuid()).\(wireSession).\(text)")
  }

  @Test(arguments: [
    "13519d1e-3988-4bac-a4dd-c00199870edb", "13519D1E-3988-4BAC-A4DD-C00199870EDb",
    "13519D1E39884BACA4DDC00199870EDB", "{13519D1E-3988-4BAC-A4DD-C00199870EDB}",
  ])
  func rejectsIdentifiersThatAreNotCanonical(text: String) {
    for line in ["surfaces 1 0 1 \(text) 123 64 64 256", "surface 1 0 1 \(text) 1 1"] {
      #expect(throws: EngineError.protocolViolation(line: line)) { try EngineEvent(line: line) }
    }
  }

  @Test func theFirstFrameCanUseAndReleaseSlotZero() throws {
    let id = SurfaceGeneration(window: 1, generation: 1, pool: uuid)
    let frame = EngineSurfaceFrame(id: id, sequence: 1, slot: 0)
    let fields = "1 1 1 \(uuid.uuidString) 1 0"
    #expect(try EngineEvent(line: "surface \(fields)") == .surfaceFrame(frame))
    #expect(try SurfaceCommand.release(frame).encoded() == "surface-release \(fields)")
  }

  @Test(arguments: [(0, 0), (1, -1), (1, 3)])
  func invalidRelease(sequence: Int, slot: Int) {
    let id = SurfaceGeneration(window: 31, generation: 0, pool: uuid)
    let frame = EngineSurfaceFrame(id: id, sequence: UInt64(sequence), slot: slot)
    #expect(throws: EngineError.self) { try EngineCommand.surface(.release(frame)).encoded() }
  }
}
