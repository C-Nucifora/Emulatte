#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import EngineClient

@Suite("Engine channel", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct EngineChannelTests {
  private let window = WindowLease(display: 3, number: 0x0102)!
  /// Longer than this suite may run.
  private static let never = Duration.seconds(1000)

  @Test func aLeaseNeedsAWindowsDisplayAndANumber() {
    #expect(WindowLease(display: 0, number: 1) == nil)
    #expect(WindowLease(display: 16, number: 1) == nil)
    #expect(WindowLease(display: 1, number: 0) == nil)
    #expect(WindowLease(display: 15, number: 1) != nil)
  }

  @Test func recordsHaveTheAgreedBytes() {
    #expect(
      EngineChannel.record(kind: 2, role: .window(window), id: 0x0304)
        == [1, 2, 2, 3, 2, 1, 0, 0, 4, 3, 0, 0, 0, 0, 0, 0])
    #expect(
      EngineChannel.record(kind: 1, role: .manager, id: 1)
        == [1, 1, 1, 255, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
  }

  @Test func theEngineGetsTheOtherEndOfTheConnection() async throws {
    let engine = try StandInEngine()
    let own = try engine.channel.open(.control, as: .manager)
    let (record, passed) = try await engine.next()
    defer { close(passed) }
    #expect(record.prefix(4) == [1, 1, 1, 255])
    #expect(write(own.descriptor, "a", 1) == 1)
    #expect(try await byte(from: passed) == UInt8(ascii: "a"))
    #expect(write(passed, "b", 1) == 1)
    #expect(try await byte(from: own.descriptor) == UInt8(ascii: "b"))
    #expect(fcntl(own.descriptor, F_GETFD) & FD_CLOEXEC != 0)
  }

  /// A descriptor in flight needs an owner until the engine answers.
  @Test func theCopyStaysOpenUntilTheAnswer() async throws {
    let engine = try StandInEngine()
    let results = Results()
    let own = try engine.channel.open(.guest, as: .window(window)) { results.add($0) }
    let (record, passed) = try await engine.next()
    close(passed)
    // Records go out one by one, so the first has left the writer by then.
    let later = try engine.channel.open(.guest, as: .manager)
    close(try await engine.next().passed)
    withExtendedLifetime(later) {}
    #expect(!isReadable(own.descriptor))
    engine.answer(4, to: record)
    #expect(try await byte(from: own.descriptor) == nil)
    #expect(await results.next() == .connectionRefused(result: 4))
  }

  @Test func answersMatchByIDAndCanArriveInPieces() async throws {
    let engine = try StandInEngine()
    let first = Results(), second = Results()
    let connections = [
      try engine.channel.open(.guest, as: .manager) { first.add($0) },
      try engine.channel.open(.guest, as: .manager) { second.add($0) },
    ]
    defer { withExtendedLifetime(connections) {} }
    let (one, a) = try await engine.next()
    let (two, b) = try await engine.next()
    defer { for passed in [a, b] { close(passed) } }
    engine.send(Array(engine.bytes(0, to: two)[..<5]))
    engine.send(Array(engine.bytes(0, to: two)[5...]) + engine.bytes(5, to: one))
    #expect(await second.next() == nil)
    #expect(await first.next() == .connectionRefused(result: 5))
  }

  @Test func endingALeaseWaitsForTheEngine() async throws {
    let engine = try StandInEngine()
    // Only something that waits can be cancelled.
    let cancelled = Task { try await engine.channel.end(window) }
    let first = try await engine.next(passing: false).record
    #expect(first.prefix(8) == [1, 3, 2, 3, 2, 1, 0, 0])
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let ending = Task { try await engine.channel.end(window) }
    let second = try await engine.next(passing: false).record
    engine.answer(0, to: first)
    engine.answer(0, to: second)
    try await ending.value
  }

  /// Without this, a window would wait for an engine that is gone.
  @Test func theEnginesExitEndsWhatIsWaiting() async throws {
    let engine = try StandInEngine()
    let results = Results()
    let own = try engine.channel.open(.control, as: .manager) { results.add($0) }
    engine.exit()
    #expect(await results.next() == .disconnected)
    #expect(try await byte(from: own.descriptor) == nil)
    #expect(throws: EngineError.disconnected) {
      try engine.channel.open(.control, as: .manager)
    }
  }

  @Test func aWindowGetsItsConnectionOnceTheEngineAccepts() async throws {
    let engine = try StandInEngine()
    let pending = engine.channel.accepted(.guest, as: .window(window), within: Self.never)
    let (record, passed) = try await engine.next()
    defer { close(passed) }
    engine.answer(0, to: record)
    let own = try await pending.value()
    #expect(write(passed, "b", 1) == 1)
    #expect(try await byte(from: own.descriptor) == UInt8(ascii: "b"))
    let refused = engine.channel.accepted(.guest, as: .window(window), within: Self.never)
    let (second, other) = try await engine.next()
    defer { close(other) }
    engine.answer(4, to: second)
    await #expect(throws: EngineError.connectionRefused(result: 4)) { _ = try await refused.value() }
  }

  /// The reviewer's case: a launcher goes while the engine still owes an answer.
  @Test func givingUpOnAStalledEngineReleasesTheCaller() async throws {
    let engine = try StandInEngine()
    let silent = engine.channel.accepted(.guest, as: .window(window), within: .milliseconds(50))
    await #expect(throws: EngineError.noReply(command: "connection")) { _ = try await silent.value() }
    let gone = engine.channel.accepted(.guest, as: .window(window), within: Self.never)
    gone.cancel()
    await #expect(throws: EngineError.closed) { _ = try await gone.value() }
    // The engine accepts both after all. Nobody has the other ends, so they close.
    for _ in 0..<2 {
      let (record, passed) = try await engine.next()
      defer { close(passed) }
      engine.answer(0, to: record)
      #expect(try await byte(from: passed) == nil)
    }
    let own = try engine.channel.open(.control, as: .manager)
    let (_, passed) = try await engine.next()
    defer { close(passed) }
    withExtendedLifetime(own) {}
  }

  /// The engine reads every record and answers none.
  @Test func anEngineThatNeverAnswersCannotCollectConnections() async throws {
    let engine = try StandInEngine()
    let windows = EngineChannel.outstandingWindowLimit
    var passed: [Int32] = []
    defer { for descriptor in passed { close(descriptor) } }
    var records: [[UInt8]] = []
    func readOne() async throws {
      let (record, descriptor) = try await engine.next()
      records.append(record)
      passed.append(descriptor)
    }
    for _ in 0..<windows {
      // Giving up doesn't make room, because the record still holds an open file.
      engine.channel.accepted(.guest, as: .window(window), within: Self.never).cancel()
      try await readOne()
    }
    await #expect(throws: EngineError.connectionRefused(result: 4)) {
      _ = try await engine.channel.accepted(.guest, as: .window(window), within: Self.never).value()
    }
    // The manager still has room, up to its own limit.
    for _ in windows..<EngineChannel.outstandingLimit {
      _ = try engine.channel.open(.control, as: .manager)
      try await readOne()
    }
    #expect(throws: EngineError.connectionRefused(result: 4)) {
      try engine.channel.open(.control, as: .manager)
    }
    // A window can always end.
    let ending = Task { try await engine.channel.end(window) }
    let end = try await engine.next(passing: false).record
    #expect(end[1] == 3)
    engine.answer(0, to: end)
    try await ending.value
    // One answer makes room for one more.
    engine.answer(0, to: records[0])
    var again: OwnedDescriptor?
    // The answer arrives on the app's own queue. This suite's limit ends a wait for
    // room that never comes.
    while again == nil {
      again = try? engine.channel.open(.control, as: .manager)
      if again == nil { try await Task.sleep(for: .milliseconds(1)) }
    }
    try await readOne()
  }

  /// The reviewer's case, with the role that a window gets on an older image, and
  /// with the manager's own errands for launchers.
  @Test(arguments: [false, true])
  func whatLaunchersCauseNeverUsesTheManagersRoom(isErrand: Bool) async throws {
    let engine = try StandInEngine()
    let errands = LauncherErrands(engine.channel)
    var passed: [Int32] = []
    defer { for descriptor in passed { close(descriptor) } }
    var refused = 0
    for _ in 0..<EngineChannel.outstandingLimit {
      let pending =
        isErrand ? errands.begin(.guest) : engine.channel.accepted(.guest, as: .manager, within: Self.never)
      let isRefused = Mutex(false)
      pending.whenFinished { outcome in
        if case .failure(.connectionRefused(result: 4)) = outcome { isRefused.withLock { $0 = true } }
      }
      pending.cancel()
      if isRefused.withLock({ $0 }) { refused += 1 } else { passed.append(try await engine.next().passed) }
    }
    #expect(passed.count == EngineChannel.outstandingWindowLimit)
    #expect(refused == EngineChannel.outstandingLimit - EngineChannel.outstandingWindowLimit)
    let own = try engine.channel.open(.control, as: .manager)
    let (record, descriptor) = try await engine.next()
    passed.append(descriptor)
    #expect(record.prefix(4) == [1, 1, 1, 255])
    withExtendedLifetime(own) {}
  }

  @Test func anAnswerToNothingEndsTheChannel() async throws {
    let engine = try StandInEngine()
    let results = Results()
    _ = try engine.channel.open(.control, as: .manager) { results.add($0) }
    let (record, passed) = try await engine.next()
    defer { close(passed) }
    var wrong = record
    wrong[8] = 99
    engine.answer(0, to: wrong)
    guard case .protocolViolation = await results.next() else {
      Issue.record("The channel accepted an answer to another request.")
      return
    }
  }

  @Test func commandsAndEventsUsePassedConnections() async throws {
    let engine = try StandInEngine()
    let route = EngineRoute.passed(engine.channel)
    let control = try EngineControl(route: route)
    defer { control.close() }
    let (record, commands) = try await engine.next()
    defer { close(commands) }
    #expect(record.prefix(4) == [1, 1, 1, 255])
    let answer = Task { try await control.reply(to: "features") }
    let command = try await onOwnThread(endedBy: commands) { try readLine(from: commands) }
    #expect(command == "features")
    #expect(write(commands, "ok one\n", 7) == 7)
    #expect(try await answer.value == "one")

    let events = try EngineEvents(route: route, frames: .displays([]))
    defer { events.close() }
    let (_, stream) = try await engine.next()
    defer { close(stream) }
    #expect(try await onOwnThread(endedBy: stream) { try readLine(from: stream) } == "subscribe none")
  }

  @Test func routesAreEqualWhenTheyReachTheSameEngine() throws {
    let one = try StandInEngine(), other = try StandInEngine()
    #expect(EngineRoute.passed(one.channel) == .passed(one.channel))
    #expect(EngineRoute.passed(one.channel) != .passed(other.channel))
    #expect(EngineRoute.runtime("/a") == .runtime("/a"))
    #expect(EngineRoute.runtime("/a") != .socket("/a"))
  }

  @Test func closingTellsTheEngine() async throws {
    let engine = try StandInEngine()
    engine.channel.close()
    #expect(try await byte(from: engine.end) == nil)
    #expect(throws: EngineError.closed) { try engine.channel.open(.guest, as: .manager) }
  }
}

/// Reads records and answers them, as the engine does.
private final class StandInEngine: Sendable {
  let channel: EngineChannel
  let end: Int32
  private let owned: OwnedDescriptor

  init() throws {
    (channel, owned) = try EngineChannel.make()
    end = owned.descriptor
    atTimeLimit { [channel] in channel.close() }
  }

  deinit {
    channel.close()
    exit()
  }

  func exit() { if let end = owned.take() { close(end) } }

  /// The app writes from its own queue, which needs a thread that the tests don't hold.
  func next(passing: Bool = true) async throws -> (record: [UInt8], passed: Int32) {
    try await onOwnThread(endedBy: end) { try self.read(passing: passing) }
  }

  private func read(passing: Bool) throws -> (record: [UInt8], passed: Int32) {
    var record = [UInt8](repeating: 0, count: 16)
    var control = [Int32](repeating: 0, count: 16)
    var passed: Int32 = -1
    let count = record.withUnsafeMutableBytes { bytes in
      control.withUnsafeMutableBytes { control in
        var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
        return withUnsafeMutablePointer(to: &part) { part in
          var message = msghdr()
          message.msg_iov = part
          message.msg_iovlen = 1
          message.msg_control = control.baseAddress
          message.msg_controllen = numericCast(control.count)
          let count = recvmsg(end, &message, 0)
          // The descriptor is the last thing in the only control message.
          if message.msg_controllen > 0 {
            let length = Int(control.loadUnaligned(as: cmsghdr.self).cmsg_len)
            passed = control.loadUnaligned(fromByteOffset: length - 4, as: Int32.self)
          }
          return count
        }
      }
    }
    guard count == 16, (passed >= 0) == passing else { throw POSIXError(.EIO) }
    return (record, passed)
  }

  func bytes(_ result: UInt8, to record: [UInt8]) -> [UInt8] {
    [1, result, 0, 0, 0, 0, 0, 0] + record[8...]
  }

  func answer(_ result: UInt8, to record: [UInt8]) { send(bytes(result, to: record)) }

  func send(_ bytes: [UInt8]) { #expect(write(end, bytes, bytes.count) == bytes.count) }
}

/// The error of each completion, or nil for a success.
private final class Results: Sendable {
  private let stream = AsyncStream.makeStream(of: EngineError?.self)

  func add(_ result: Result<Void, EngineError>) {
    if case .failure(let error) = result {
      stream.continuation.yield(error)
    } else {
      stream.continuation.yield(nil)
    }
  }

  func next() async -> EngineError? {
    for await error in stream.stream { return error }
    return nil
  }
}

/// Doesn't wait.
private func isReadable(_ descriptor: Int32) -> Bool {
  var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
  return poll(&entry, 1, 0) == 1
}

/// The next byte, or nil at the end of the connection.
private func byte(from descriptor: Int32) async throws -> UInt8? {
  try await onOwnThread(endedBy: descriptor) {
    var byte: UInt8 = 0
    let count = read(descriptor, &byte, 1)
    guard count >= 0 else { throw POSIXError(.EIO) }
    return count == 0 ? nil : byte
  }
}
