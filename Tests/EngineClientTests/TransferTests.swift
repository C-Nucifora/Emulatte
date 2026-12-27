import Testing

@testable import EngineClient

@Suite("Messages with a time limit", .timeLimit(.minutes(1)))
struct TransferTests {
  @Test func aWholeMessageCrosses() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let bytes = (0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) }
    async let sent: Void = {
      try one.write(bytes, within: .seconds(20))
      one.close()
    }()
    #expect(try other.readToEnd(limit: 4_000_000, within: .seconds(20)) == bytes)
    try await sent
  }

  @Test func oneByteTooManyIsEnoughToKnow() throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    try one.write([1, 2, 3, 4, 5], within: .seconds(5))
    #expect(try other.readToEnd(limit: 3, within: .seconds(5)).count == 4)
  }

  /// A live app that stops halfway through its report.
  @Test func aWriterThatStallsEndsTheRead() throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    try one.write([1], within: .seconds(5))
    #expect(throws: TransferError.timedOut) {
      try other.readToEnd(limit: 10, within: .milliseconds(50))
    }
  }

  @Test func aReaderThatStallsEndsTheWrite() throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    #expect(throws: TransferError.timedOut) {
      try one.write([UInt8](repeating: 0, count: 16 << 20), within: .milliseconds(50))
    }
    withExtendedLifetime(other) {}
  }

  @Test func aReaderThatLeavesEndsTheWrite() throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    other.close()
    #expect(throws: (any Error).self) { try one.write([1], within: .seconds(5)) }
  }
}
