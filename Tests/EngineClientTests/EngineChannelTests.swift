#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import EngineClient

@Suite("Engine channel", .timeLimit(.minutes(1)))
struct EngineChannelTests {
  private let window = WindowLease(display: 3, number: 0x0102)!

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

  @Test func theEngineGetsTheOtherEndOfTheConnection() throws {
    let engine = try StandInEngine()
    let own = try engine.channel.open(.control, as: .manager)
    let (record, passed) = try engine.next()
    defer { close(passed) }
    #expect(record.prefix(4) == [1, 1, 1, 255])
    #expect(write(own.descriptor, "a", 1) == 1)
    #expect(try byte(from: passed) == UInt8(ascii: "a"))
    #expect(write(passed, "b", 1) == 1)
    #expect(try byte(from: own.descriptor) == UInt8(ascii: "b"))
    #expect(fcntl(own.descriptor, F_GETFD) & FD_CLOEXEC != 0)
  }

  /// A descriptor in flight needs an owner until the engine answers.
  @Test func theCopyStaysOpenUntilTheAnswer() async throws {
    let engine = try StandInEngine()
    let results = Results()
    let own = try engine.channel.open(.guest, as: .window(window)) { results.add($0) }
    let (record, passed) = try engine.next()
    close(passed)
    // Records go out one by one, so the first has left the writer by then.
    let later = try engine.channel.open(.guest, as: .manager)
    close(try engine.next().passed)
    withExtendedLifetime(later) {}
    #expect(!isReadable(own.descriptor, within: 0))
    engine.answer(4, to: record)
    #expect(try byte(from: own.descriptor) == nil)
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
    let (one, a) = try engine.next()
    let (two, b) = try engine.next()
    defer { for passed in [a, b] { close(passed) } }
    engine.send(Array(engine.bytes(0, to: two)[..<5]))
    engine.send(Array(engine.bytes(0, to: two)[5...]) + engine.bytes(5, to: one))
    #expect(await second.next() == nil)
    #expect(await first.next() == .connectionRefused(result: 5))
  }

  @Test func endingALeaseWaitsForTheEngine() async throws {
    let engine = try StandInEngine()
    let events = Mutex<[String]>([])
    let ending = Task {
      try await engine.channel.end(window)
      events.withLock { $0.append("ended") }
    }
    let record = try await blocking { try engine.next(passing: false).record }
    #expect(record.prefix(8) == [1, 3, 2, 3, 2, 1, 0, 0])
    // An answer to somebody else doesn't end it.
    let results = Results()
    let own = try engine.channel.open(.guest, as: .manager) { results.add($0) }
    let (other, passed) = try await blocking { try engine.next() }
    engine.answer(0, to: other)
    #expect(await results.next() == nil)
    for _ in 0..<100 { await Task.yield() }
    events.withLock { $0.append("answered") }
    engine.answer(0, to: record)
    try await ending.value
    #expect(events.withLock { $0 } == ["answered", "ended"])
    close(passed)
    withExtendedLifetime(own) {}
  }

  /// Without this, a window would wait for an engine that is gone.
  @Test func theEnginesExitEndsWhatIsWaiting() async throws {
    let engine = try StandInEngine()
    let results = Results()
    let own = try engine.channel.open(.control, as: .manager) { results.add($0) }
    engine.exit()
    #expect(await results.next() == .disconnected)
    #expect(try byte(from: own.descriptor) == nil)
    #expect(throws: EngineError.disconnected) {
      try engine.channel.open(.control, as: .manager)
    }
  }

  @Test func aWindowGetsItsConnectionOnceTheEngineAccepts() async throws {
    let engine = try StandInEngine()
    let pending = engine.channel.accepted(.guest, as: .window(window))
    let (record, passed) = try engine.next()
    defer { close(passed) }
    engine.answer(0, to: record)
    let own = try await pending.value()
    #expect(write(passed, "b", 1) == 1)
    #expect(try byte(from: own.descriptor) == UInt8(ascii: "b"))
    let refused = engine.channel.accepted(.guest, as: .window(window))
    let (second, other) = try engine.next()
    defer { close(other) }
    engine.answer(4, to: second)
    await #expect(throws: EngineError.connectionRefused(result: 4)) { _ = try await refused.value() }
  }

  /// The reviewer's case: a launcher goes while the engine still owes an answer.
  @Test func givingUpOnAStalledEngineReleasesTheCaller() async throws {
    let engine = try StandInEngine()
    let silent = engine.channel.accepted(.guest, as: .window(window), within: .milliseconds(50))
    await #expect(throws: EngineError.noReply(command: "connection")) { _ = try await silent.value() }
    let gone = engine.channel.accepted(.guest, as: .window(window))
    gone.cancel()
    await #expect(throws: EngineError.closed) { _ = try await gone.value() }
    // The engine accepts both after all. Nobody has the other ends, so they close.
    for _ in 0..<2 {
      let (record, passed) = try engine.next()
      defer { close(passed) }
      engine.answer(0, to: record)
      #expect(try byte(from: passed) == nil)
    }
    let own = try engine.channel.open(.control, as: .manager)
    let (_, passed) = try engine.next()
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
    func readOne() throws {
      let (record, descriptor) = try engine.next()
      records.append(record)
      passed.append(descriptor)
    }
    for _ in 0..<windows {
      // Giving up doesn't make room, because the record still holds an open file.
      engine.channel.accepted(.guest, as: .window(window)).cancel()
      try readOne()
    }
    await #expect(throws: EngineError.connectionRefused(result: 4)) {
      _ = try await engine.channel.accepted(.guest, as: .window(window)).value()
    }
    // The manager still has room, up to its own limit.
    for _ in windows..<EngineChannel.outstandingLimit {
      _ = try engine.channel.open(.control, as: .manager)
      try readOne()
    }
    #expect(throws: EngineError.connectionRefused(result: 4)) {
      try engine.channel.open(.control, as: .manager)
    }
    // A window can always end.
    let ending = Task { try await engine.channel.end(window) }
    let end = try await blocking { try engine.next(passing: false).record }
    #expect(end[1] == 3)
    engine.answer(0, to: end)
    try await ending.value
    // One answer makes room for one more.
    engine.answer(0, to: records[0])
    var again: OwnedDescriptor?
    for _ in 0..<1000 where again == nil {
      again = try? engine.channel.open(.control, as: .manager)
      if again == nil { try await Task.sleep(for: .milliseconds(1)) }
    }
    #expect(again != nil)
    try readOne()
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
        isErrand ? errands.begin(.guest) : engine.channel.accepted(.guest, as: .manager)
      let isRefused = Mutex(false)
      pending.whenFinished { outcome in
        if case .failure(.connectionRefused(result: 4)) = outcome { isRefused.withLock { $0 = true } }
      }
      pending.cancel()
      if isRefused.withLock({ $0 }) { refused += 1 } else { passed.append(try engine.next().passed) }
    }
    #expect(passed.count == EngineChannel.outstandingWindowLimit)
    #expect(refused == EngineChannel.outstandingLimit - EngineChannel.outstandingWindowLimit)
    let own = try engine.channel.open(.control, as: .manager)
    let (record, descriptor) = try engine.next()
    passed.append(descriptor)
    #expect(record.prefix(4) == [1, 1, 1, 255])
    withExtendedLifetime(own) {}
  }

  @Test func anAnswerToNothingEndsTheChannel() async throws {
    let engine = try StandInEngine()
    let results = Results()
    _ = try engine.channel.open(.control, as: .manager) { results.add($0) }
    let (record, passed) = try engine.next()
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
    let (record, commands) = try engine.next()
    defer { close(commands) }
    #expect(record.prefix(4) == [1, 1, 1, 255])
    let answer = Task { try await control.reply(to: "features") }
    let command = try await blocking { try readLine(from: commands) }
    #expect(command == "features")
    #expect(write(commands, "ok one\n", 7) == 7)
    #expect(try await answer.value == "one")

    let events = try EngineEvents(route: route, frames: .displays([]))
    defer { events.close() }
    let (_, stream) = try engine.next()
    defer { close(stream) }
    #expect(try readLine(from: stream) == "subscribe none")
  }

  @Test func routesAreEqualWhenTheyReachTheSameEngine() throws {
    let one = try StandInEngine(), other = try StandInEngine()
    #expect(EngineRoute.passed(one.channel) == .passed(one.channel))
    #expect(EngineRoute.passed(one.channel) != .passed(other.channel))
    #expect(EngineRoute.runtime("/a") == .runtime("/a"))
    #expect(EngineRoute.runtime("/a") != .socket("/a"))
  }

  @Test func closingTellsTheEngine() throws {
    let engine = try StandInEngine()
    engine.channel.close()
    #expect(try byte(from: engine.end) == nil)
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
  }

  deinit {
    channel.close()
    exit()
  }

  func exit() { if let end = owned.take() { close(end) } }

  func next(passing: Bool = true) throws -> (record: [UInt8], passed: Int32) {
    try #require(isReadable(end, within: 60_000))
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
    try #require(count == 16)
    try #require((passed >= 0) == passing)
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

private func isReadable(_ descriptor: Int32, within milliseconds: Int32) -> Bool {
  var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
  return poll(&entry, 1, milliseconds) == 1
}

/// The next byte, or nil at the end of the connection.
private func byte(from descriptor: Int32) throws -> UInt8? {
  try #require(isReadable(descriptor, within: 60_000))
  var byte: UInt8 = 0
  let count = read(descriptor, &byte, 1)
  try #require(count >= 0)
  return count == 0 ? nil : byte
}
