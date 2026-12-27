#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Synchronization
import Testing

@testable import EngineClient

@Suite("Whether the engine answers", .timeLimit(.minutes(1)))
struct AnswerWatchTests {
  /// What the watch says, in order.
  private final class News: Sendable {
    let all = Mutex<[Bool]>([])
    func watch(_ limit: Duration) -> AnswerWatch {
      AnswerWatch(limit: limit) { operation in self.all.withLock { $0.append(operation != nil) } }
    }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(1)) }
  }

  /// Two connections, each with commands of its own.
  @Test func theOldestOverdueOperationIsNamed() async throws {
    let news = Mutex<[AnswerWatch.Operation?]>([])
    let watch = AnswerWatch(limit: .milliseconds(50)) { operation in
      news.withLock { $0.append(operation) }
    }
    var control = AnswerTimes(), channel = AnswerTimes()
    control.report(to: watch)
    channel.report(to: watch)
    let pause = control.add(.init(line: "pause"))
    control.sent(pause)
    try await waitUntil { watch.isStalled }
    let lease = channel.add(.other)
    channel.sent(lease)
    try await Task.sleep(for: .milliseconds(150))
    #expect(news.withLock { $0 } == [.pause])
    control.answered(pause)
    #expect(watch.isStalled)
    channel.answered(lease)
    #expect(!watch.isStalled && news.withLock { $0 } == [.pause, .other, nil])
  }

  /// A slow writer on this Mac is not the engine's fault, and has its own limit.
  @Test func theTimeStartsWhenTheCommandIsWritten() async throws {
    let news = News()
    var patient = AnswerTimes()
    let watch = news.watch(.milliseconds(500))
    patient.report(to: watch)
    let late = patient.add(.other)
    try await Task.sleep(for: .milliseconds(700))
    #expect(!watch.isStalled)
    patient.sent(late)
    #expect(!watch.isStalled)
    patient.answered(late)
    // The writer can say so after the answer, and that starts nothing.
    let quick = patient.add(.other)
    patient.answered(quick)
    patient.sent(quick)
    try await Task.sleep(for: .milliseconds(700))
    #expect(news.all.withLock { $0 }.isEmpty)
    // A writer that never gets anywhere is noticed too.
    var stuck = AnswerTimes()
    let other = AnswerWatch(limit: .seconds(50), writingLimit: .milliseconds(30))
    stuck.report(to: other)
    let command = stuck.add(.other)
    try await waitUntil { other.isStalled }
    stuck.sent(command)
    #expect(!other.isStalled)
  }

  @Test func eachOperationHasItsSentence() {
    func text(_ line: String) -> String { AnswerWatch.Operation(line: line).overdueText }
    #expect(text("pause").hasPrefix("Android hasn’t finished pausing."))
    #expect(text("resume").hasPrefix("Android hasn’t resumed."))
    for line in ["microphone on", "microphone off"] {
      #expect(text(line).hasPrefix("Android hasn’t confirmed the microphone change."))
    }
    #expect(text("display 3 off") == LinkRefusal.text(for: LinkRefusal.engineStalled.rawValue))
  }

  /// The reviewer's case, a little faster: a slow engine that answers each command well
  /// inside its time, and together takes longer than that.
  @Test func slowAnswersInARowAreNoStall() async throws {
    let (own, end) = try OwnedDescriptor.socketPair()
    let control = EngineControl(EngineConnection(passed: try #require(own.take())))
    let news = News()
    control.report(to: news.watch(.seconds(2)))
    let answered = Mutex(0)
    // Something else is ahead of what frees the panel.
    for command in [EngineCommand.pause, .resume] {
      control.post(command) { _ in answered.withLock { $0 += 1 } }
    }
    let unplug = Task { await control.unplug(3) }
    for _ in 0..<4 {
      try await Task.sleep(for: .milliseconds(700))
      try await Task.detached {
        _ = try readLine(from: end.descriptor)
        #expect(write(end.descriptor, "ok\n", 3) == 3)
      }.value
    }
    #expect(await unplug.value && answered.withLock { $0 } == 2)
    #expect(news.all.withLock { $0 }.isEmpty)
  }

  @Test func theEndOfAConnectionEndsItsStall() async throws {
    let (own, end) = try OwnedDescriptor.socketPair()
    let control = EngineControl(EngineConnection(passed: try #require(own.take())))
    // This one was sent before anybody watched.
    control.post(.pause)
    let news = News()
    let watch = news.watch(.milliseconds(30))
    control.report(to: watch)
    try await waitUntil { watch.isStalled }
    end.close()
    try await waitUntil { !watch.isStalled }
    #expect(news.all.withLock { $0 } == [true, false])
  }

  /// The reviewer's case, faster: windows that close together, and an engine that
  /// answers one record after another.
  @Test func leaseEndsThatWaitForEachOtherAreNoStall() async throws {
    let (channel, engineEnd) = try EngineChannel.make()
    let news = News()
    channel.report(to: news.watch(.seconds(1)))
    let ends = try (1...15).map { display in
      let lease = try #require(WindowLease(display: display, number: 1))
      return Task { try await channel.end(lease) }
    }
    try await Task.detached {
      for _ in ends {
        var record = [UInt8](repeating: 0, count: 16)
        #expect(recv(engineEnd.descriptor, &record, 16, Int32(MSG_WAITALL)) == 16)
        try await Task.sleep(for: .milliseconds(120))
        let answer = [UInt8(1), 0] + [UInt8](repeating: 0, count: 6) + record[8...]
        #expect(write(engineEnd.descriptor, answer, 16) == 16)
      }
    }.value
    for end in ends { try await end.value }
    #expect(news.all.withLock { $0 }.isEmpty)
  }

  @Test func aSilentChannelIsAStall() async throws {
    let (channel, engineEnd) = try EngineChannel.make()
    let news = News()
    let watch = news.watch(.milliseconds(200))
    channel.report(to: watch)
    let lease = try #require(WindowLease(display: 3, number: 1))
    let ending = Task { try await channel.end(lease) }
    let record = await Task.detached {
      var record = [UInt8](repeating: 0, count: 16)
      #expect(recv(engineEnd.descriptor, &record, 16, Int32(MSG_WAITALL)) == 16)
      return record
    }.value
    try await waitUntil { watch.isStalled }
    let answer = [UInt8(1), 0] + [UInt8](repeating: 0, count: 6) + record[8...]
    #expect(write(engineEnd.descriptor, answer, 16) == 16)
    try await ending.value
    #expect(!watch.isStalled)
    // The end of Android leaves nothing overdue either.
    let last = Task { try? await channel.end(lease) }
    try await waitUntil { watch.isStalled }
    channel.close()
    await last.value
    #expect(news.all.withLock { $0 } == [true, false, true, false])
  }
}
