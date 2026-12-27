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
      AnswerWatch(limit: limit) { isStalled in self.all.withLock { $0.append(isStalled) } }
    }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(1)) }
  }

  @Test func stalledExactlyWhileOneIsOverdue() async throws {
    let news = News()
    let watch = news.watch(.milliseconds(30))
    let first = watch.began(), second = watch.began()
    #expect(!watch.isStalled)
    try await waitUntil { watch.isStalled }
    try await Task.sleep(for: .milliseconds(60))
    watch.ended(first)
    #expect(watch.isStalled)
    watch.ended(second)
    #expect(!watch.isStalled && news.all.withLock { $0 } == [true, false])
    watch.ended(watch.began())
    try await Task.sleep(for: .milliseconds(60))
    #expect(news.all.withLock { $0 } == [true, false])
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

  @Test func recordsOnTheChannelCountOneByOne() async throws {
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
