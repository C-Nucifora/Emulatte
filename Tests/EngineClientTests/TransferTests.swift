#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Testing

@testable import EngineClient

@Suite("Messages with a time limit", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct TransferTests {
  @Test func aWholeMessageCrosses() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let bytes = (0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) }
    async let sent: Void = onOwnThread(endedBy: one.descriptor) {
      try one.write(bytes, within: .seconds(1000))
      // Ends the message. Closing it here could hit a socket of another test.
      guard shutdown(one.descriptor, Int32(SHUT_WR)) == 0 else { throw TransferError.failed(errno) }
    }
    async let read = onOwnThread(endedBy: other.descriptor) { try other.readToEnd(limit: 4_000_000, within: .seconds(1000)) }
    #expect(try await read == bytes)
    try await sent
    one.close()
  }

  @Test func oneByteTooManyIsEnoughToKnow() throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    try one.write([1, 2, 3, 4, 5], within: .seconds(1000))
    #expect(try other.readToEnd(limit: 3, within: .seconds(1000)).count == 4)
  }

  /// A live app that stops halfway through its report.
  @Test func aWriterThatStallsEndsTheRead() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    try one.write([1], within: .seconds(1000))
    // Only the limit itself can end this, so any load is fine.
    await #expect(throws: TransferError.timedOut) {
      try await onOwnThread(endedBy: other.descriptor) {
        try other.readToEnd(limit: 10, within: .milliseconds(50))
      }
    }
    withExtendedLifetime(one) {}
  }

  @Test func aReaderThatStallsEndsTheWrite() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    await #expect(throws: TransferError.timedOut) {
      try await onOwnThread(endedBy: one.descriptor) {
        try one.write([UInt8](repeating: 0, count: 16 << 20), within: .milliseconds(50))
      }
    }
    withExtendedLifetime(other) {}
  }

  @Test func aReaderThatLeavesEndsTheWrite() throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    other.close()
    #expect(throws: (any Error).self) { try one.write([1], within: .seconds(1000)) }
  }
}
