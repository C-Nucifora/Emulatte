#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import EngineClient

@Suite("Whether the engine answers", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct AnswerWatchTests {
  private static let limit = LinkLimits.engineAnswers

  /// What the watch says, in order, by a clock that the test moves.
  private final class News: Sendable {
    let all = Mutex<[AnswerWatch.Operation?]>([])
    let time = ManualTime()
    var watch: AnswerWatch {
      AnswerWatch(later: time.later) { operation in self.all.withLock { $0.append(operation) } }
    }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(1)) }
  }

  /// Lets the limit pass, and checks that nothing comes a tick early.
  private func reach(_ limit: Duration, _ news: News, _ watch: AnswerWatch) {
    let before = watch.isStalled
    news.time.pass(limit - ManualTime.tick)
    #expect(watch.isStalled == before)
    news.time.pass(ManualTime.tick)
    #expect(watch.isStalled)
  }

  /// Two connections, each with commands of its own.
  @Test func theOldestOverdueOperationIsNamed() {
    let news = News()
    let watch = news.watch
    var control = AnswerTimes(), channel = AnswerTimes()
    control.report(to: watch)
    channel.report(to: watch)
    let pause = control.add(.init(line: "pause"))
    control.sent(pause)
    reach(Self.limit, news, watch)
    let lease = channel.add(.other)
    channel.sent(lease)
    reach(Self.limit, news, watch)
    #expect(news.all.withLock { $0 } == [.pause])
    control.answered(pause)
    #expect(watch.isStalled)
    channel.answered(lease)
    #expect(!watch.isStalled && news.all.withLock { $0 } == [.pause, .other, nil])
  }

  /// A slow writer on this Mac is not the engine's fault, and has its own limit.
  @Test func theTimeStartsWhenTheCommandIsWritten() {
    let news = News()
    let watch = news.watch
    var times = AnswerTimes()
    times.report(to: watch)
    let late = times.add(.other)
    news.time.pass(Self.limit * 2)
    #expect(!watch.isStalled)
    times.sent(late)
    // Ten seconds from here, and not from when it was added.
    reach(Self.limit, news, watch)
    times.answered(late)
    #expect(!watch.isStalled)
    // The writer can say so after the answer, and that starts nothing.
    let quick = times.add(.other)
    times.answered(quick)
    times.sent(quick)
    news.time.pass(.seconds(1000))
    #expect(news.all.withLock { $0 } == [.other, nil])
    // A writer that never gets anywhere is noticed too.
    let stuck = times.add(.other)
    reach(LinkLimits.channelStall, news, watch)
    times.sent(stuck)
    #expect(!watch.isStalled)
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

  /// The reviewer's case: a slow engine that answers each command well inside its
  /// time, and together takes longer than that.
  @Test func slowAnswersInARowAreNoStall() async throws {
    let (own, end) = try OwnedDescriptor.socketPair()
    let control = EngineControl(EngineConnection(passed: try #require(own.take())))
    atTimeLimit { control.close() }
    let news = News()
    control.report(to: news.watch)
    let answered = Mutex(0)
    // Something else is ahead of what frees the panel.
    for command in [EngineCommand.pause, .resume] {
      control.post(command) { _ in answered.withLock { $0 += 1 } }
    }
    let unplug = Task { await control.unplug(3) }
    for number in 1...4 {
      // Its own time has started, and not before the last answer.
      try await news.time.started(number, of: Self.limit)
      news.time.pass(.milliseconds(3500))
      try await onOwnThread(endedBy: end.descriptor) {
        _ = try readLine(from: end.descriptor)
        try writeAll(Data("ok\n".utf8), to: end.descriptor)
      }
    }
    #expect(await unplug.value && answered.withLock { $0 } == 2)
    #expect(news.all.withLock { $0 }.isEmpty)
  }

  @Test func theEndOfAConnectionEndsItsStall() async throws {
    let (own, end) = try OwnedDescriptor.socketPair()
    let control = EngineControl(EngineConnection(passed: try #require(own.take())))
    atTimeLimit { control.close() }
    // This one was sent before anybody watched.
    control.post(.pause)
    let news = News()
    let watch = news.watch
    control.report(to: watch)
    try await news.time.started(1, of: Self.limit)
    reach(Self.limit, news, watch)
    end.close()
    try await waitUntil { !watch.isStalled }
    #expect(news.all.withLock { $0 } == [.pause, nil])
  }

  /// Answers the next record on the channel as the engine does.
  private func answerRecord(on engineEnd: OwnedDescriptor) async throws {
    try await onOwnThread(endedBy: engineEnd.descriptor) {
      var record = [UInt8](repeating: 0, count: 16)
      guard recv(engineEnd.descriptor, &record, 16, Int32(MSG_WAITALL)) == 16 else {
        throw POSIXError(.EIO)
      }
      let answer = [UInt8(1), 0] + [UInt8](repeating: 0, count: 6) + record[8...]
      try writeAll(Data(answer), to: engineEnd.descriptor)
    }
  }

  /// The reviewer's case: windows that close together, and an engine that answers
  /// one record after another.
  @Test func leaseEndsThatWaitForEachOtherAreNoStall() async throws {
    let (channel, engineEnd) = try EngineChannel.make()
    atTimeLimit { channel.close() }
    let news = News()
    channel.report(to: news.watch)
    let ends = try (1...15).map { display in
      let lease = try #require(WindowLease(display: display, number: 1))
      return Task { try await channel.end(lease) }
    }
    for number in 1...15 {
      try await news.time.started(number, of: Self.limit)
      news.time.pass(.milliseconds(750))
      try await answerRecord(on: engineEnd)
    }
    for end in ends { try await end.value }
    #expect(news.all.withLock { $0 }.isEmpty)
  }

  @Test func aSilentChannelIsAStall() async throws {
    let (channel, engineEnd) = try EngineChannel.make()
    atTimeLimit { channel.close() }
    let news = News()
    let watch = news.watch
    channel.report(to: watch)
    let lease = try #require(WindowLease(display: 3, number: 1))
    let ending = Task { try await channel.end(lease) }
    try await news.time.started(1, of: Self.limit)
    reach(Self.limit, news, watch)
    try await answerRecord(on: engineEnd)
    try await ending.value
    #expect(!watch.isStalled)
    // The end of Android leaves nothing overdue either.
    let last = Task { try? await channel.end(lease) }
    try await news.time.started(2, of: Self.limit)
    reach(Self.limit, news, watch)
    channel.close()
    await last.value
    #expect(news.all.withLock { $0 } == [.other, nil, .other, nil])
  }
}
