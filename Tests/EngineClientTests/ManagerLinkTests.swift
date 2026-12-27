#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import TestSupport
import Testing

@testable import EngineClient

// A descriptor that nobody closes would otherwise hang the whole run.
@Suite("Private link", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct ManagerLinkTests {
  /// Both ends, with a manager that answers as `answer` says.
  private final class Pair: Sendable {
    let link: ManagerLink
    let manager: LauncherConnection
    let ended = AsyncStream.makeStream(of: String.self)

    init(
      _ answer: @escaping @Sendable (LinkRequest, LauncherConnection.Reply) -> Void
    ) throws {
      let (one, other) = try OwnedDescriptor.socketPair()
      let ended = ended.continuation
      // Nobody moves this clock, so no request runs out of time once it has arrived.
      // The way there still counts. The launcher writes a real deadline, and the
      // manager subtracts what the trip really took. One of 20 seconds that arrives
      // after 18 is refused at once.
      let time = ManualTime()
      manager = LauncherConnection(one, later: time.later, onRequest: answer) { _ in
        ended.yield("manager")
      }
      link = ManagerLink(other, later: time.later) { _ in ended.yield("launcher") }
      atTimeLimit { [manager, link] in
        manager.close()
        link.close()
      }
    }
  }

  /// A manager's end on a bare socket, for requests that no launcher makes.
  private func ends(after bytes: [UInt8], passing passed: OwnedDescriptor? = nil) async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let asked = Mutex(0)
    let answers = Mutex(0)
    let ended = AsyncStream.makeStream(of: Void.self)
    let manager = LauncherConnection(
      one, later: ManualTime().later, onAnswer: { _ in answers.withLock { $0 += 1 } },
      onRequest: { _, _ in asked.withLock { $0 += 1 } },
      onEnd: { _ in ended.continuation.finish() })
    let client = RecordSocket(other, onRecord: { _, _ in }, onEnd: { _ in })
    try client.send(bytes, passing: passed)
    for await _ in ended.stream {}
    #expect(asked.withLock { $0 } == 0)
    // The end of the link says it all. Seen before the queue, because an answer in there
    // may or may not go out before the link closes.
    #expect(answers.withLock { $0 } == 0)
    manager.close()
    client.close()
  }

  @Test func requestsHaveTheAgreedBytes() {
    #expect(
      LinkRecord.bytes(of: .deliver(text: "hé"), id: 0x0102)
        == [2, 7, 0, 0, 3, 0, 0, 0, 2, 1, 0, 0, 0, 0, 0, 0] + Array("hé".utf8))
    #expect(
      LinkRecord.bytes(of: .panels([1, 9]), id: 1)
        == [2, 0, 2, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
  }

  @Test func eachRequestArrivesAsItWasMade() async throws {
    let seen = Mutex<[String]>([])
    let pair = try Pair { request, reply in
      let name =
        switch request {
        case .freePanels: "free"
        case .panel: "panel"
        case .launch: "launch"
        case .deliver(let text): "deliver \(text ?? "files")"
        case .cancelDrop: "cancel"
        default: "other"
        }
      seen.withLock { $0.append(name) }
      if case .freePanels = request { reply(.panels([2, 15])) } else { reply(.done) }
    }
    guard case .panels(let used) = try await pair.link.ask(.freePanels) else {
      Issue.record("No panels")
      return
    }
    #expect(used == [2, 15])
    for request: LinkRequest in [
      .panel, .launch, .deliver(text: "a\nb"), .deliver(text: nil), .cancelDrop,
    ] {
      guard case .done = try await pair.link.ask(request) else {
        Issue.record("Not accepted")
        return
      }
    }
    #expect(
      seen.withLock { $0 } == ["free", "panel", "launch", "deliver a\nb", "deliver files", "cancel"])
  }

  @Test func aConnectionReachesTheLauncher() async throws {
    let far = Mutex<OwnedDescriptor?>(nil)
    let pair = try Pair { request, reply in
      guard case .guest = request, let (one, other) = try? OwnedDescriptor.socketPair() else {
        return reply(.refused(.noPanel))
      }
      far.withLock { $0 = one }
      reply(.connection(other))
    }
    let own = try await pair.link.begin(ConnectionKind.guest).value()
    let other = try #require(far.withLock { $0 })
    #expect(write(other.descriptor, "x", 1) == 1)
    var byte: UInt8 = 0
    // It is there already, and nothing could end a wait here.
    #expect(recv(own.descriptor, &byte, 1, Int32(MSG_DONTWAIT)) == 1)
    #expect(byte == UInt8(ascii: "x"))
    #expect(fcntl(own.descriptor, F_GETFD) & FD_CLOEXEC != 0)
    await #expect(throws: EngineError.connectionRefused(result: 20)) {
      _ = try await pair.link.begin(ConnectionKind.control).value()
    }
  }

  @Test func aFileArrivesWithoutItsPath() async throws {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path
    try Data("content".utf8).write(to: URL(filePath: path))
    defer { unlink(path) }
    let content = Mutex("")
    let pair = try Pair { request, reply in
      guard case .importFile(let file) = request else { return }
      var bytes = [UInt8](repeating: 0, count: 32)
      let count = read(file.descriptor, &bytes, bytes.count)
      content.withLock { $0 = String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self) }
      reply(.done)
    }
    _ = try await pair.link.ask(.importFile(OwnedDescriptor(open(path, O_RDONLY))))
    #expect(content.withLock { $0 } == "content")
  }

  @Test func answersMatchInAnyOrder() async throws {
    let held = Mutex<LauncherConnection.Reply?>(nil)
    let pair = try Pair { request, reply in
      if case .panel = request {
        held.withLock { $0 = reply }
      } else {
        reply(.refused(.locked))
        held.withLock { $0 }?(.done)
      }
    }
    async let first = pair.link.ask(.panel)
    while held.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(1)) }
    guard case .refused(17) = try await pair.link.ask(.launch), case .done = try await first else {
      Issue.record("The answers were mixed up.")
      return
    }
  }

  @Test func aForgottenRequestIsRefused() async throws {
    let pair = try Pair { _, _ in }
    guard case .refused(21) = try await pair.link.ask(.launch) else {
      Issue.record("The launcher would have waited for ever.")
      return
    }
  }

  @Test func theManagersEndFailsWhatIsWaiting() async throws {
    let held = Mutex<LauncherConnection.Reply?>(nil)
    let pair = try Pair { _, reply in held.withLock { $0 = reply } }
    let answer = Task { try await pair.link.ask(.launch) }
    while held.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(1)) }
    pair.manager.close()
    await #expect(throws: EngineError.disconnected) { _ = try await answer.value }
    await #expect(throws: EngineError.disconnected) { _ = try await pair.link.ask(.panel) }
  }

  @Test func theLaunchersExitReachesTheManager() async throws {
    let pair = try Pair { _, reply in reply(.done) }
    pair.link.close()
    var names: Set<String> = []
    for await name in pair.ended.stream {
      names.insert(name)
      if names.count == 2 { break }
    }
    #expect(names == ["manager", "launcher"])
  }

  @Test(arguments: [
    [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],  // Another version without a number
    [1, 7, 0, 0, 1, 0, 16, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // or with more than 1 MiB
    [2, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // Kinds
    [2, 9, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],
    [2, 1, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // Text without a drop
    [2, 7, 0, 0, 1, 0, 16, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // More than 1 MiB
    [2, 7, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0xff],  // Not UTF-8
    [2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],  // No number
    [2, 6, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // No file
  ] as [[UInt8]])
  func aWrongRequestEndsTheLink(bytes: [UInt8]) async throws { try await ends(after: bytes) }

  @Test func anUnexpectedDescriptorEndsTheLink() async throws {
    try await ends(
      after: LinkRecord.bytes(of: .launch, id: 1), passing: OwnedDescriptor(open("/dev/null", O_RDONLY)))
  }

  @Test func theLimitsOfWaitingRequestsAreExact() {
    typealias Admission = LauncherConnection.Admission
    #expect(LauncherConnection.waitingLimit == 64)
    #expect(Admission(waiting: 1) == .admit && Admission(waiting: 64) == .admit)
    #expect(Admission(waiting: 65) == .refuse && Admission(waiting: 128) == .refuse)
    #expect(Admission(waiting: 129) == .close)
  }

  @Test func oneLauncherCannotUseUpTheRoomOfAnother() async throws {
    let held = Mutex<[LauncherConnection.Reply]>([])
    let full = try Pair { _, reply in held.withLock { $0.append(reply) } }
    let other = try Pair { _, reply in reply(.done) }
    for _ in 0..<LauncherConnection.waitingLimit { full.link.post(.launch) { _ in } }
    guard case .refused(LinkRefusal.tooMany.rawValue) = try await full.link.ask(.launch) else {
      Issue.record("The first launcher should be full.")
      return
    }
    for _ in 0..<3 {
      guard case .done = try await other.link.ask(.launch) else {
        Issue.record("The second launcher should not notice.")
        return
      }
    }
    held.withLock { $0 = [] }
  }

  /// The reviewer's case: a manager that takes the request and says nothing.
  @Test func cancellingAWaitReleasesTheCallerAndKeepsTheLink() async throws {
    let held = Mutex<[LauncherConnection.Reply]>([])
    let pair = try Pair { request, reply in
      if case .guest = request { held.withLock { $0.append(reply) } } else { reply(.done) }
    }
    let waiting = Task { try await pair.link.ask(.guest) }
    while held.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { _ = try await waiting.value }
    // The answer comes after all. Nobody has its connection, so it closes.
    let far: OwnedDescriptor
    do {
      let (near, other) = try OwnedDescriptor.socketPair()
      far = other
      let reply = try #require(held.withLock { $0.popLast() })
      reply(.connection(near))
    }
    #expect(try await onOwnThread(endedBy: far.descriptor) { try far.readToEnd(limit: 1, within: .seconds(1000)) } == [])
    guard case .done = try await pair.link.ask(.launch) else {
      Issue.record("A late answer must not end the link.")
      return
    }
  }

  /// Nobody reads the other end, as when the whole manager hangs.
  @Test func aSilentManagerEndsTheWaitForAConnection() async throws {
    let (other, end) = try OwnedDescriptor.socketPair()
    let time = ManualTime()
    let link = ManagerLink(end, later: time.later) { _ in }
    atTimeLimit { link.close() }
    let answer = link.begin(LinkRequest.launch)
    let isOver = Mutex(false)
    answer.whenFinished { _ in isOver.withLock { $0 = true } }
    time.pass(LinkLimits.android - ManualTime.tick)
    #expect(!isOver.withLock { $0 })
    time.pass(ManualTime.tick)
    await #expect(throws: EngineError.noReply(command: "Emulatte")) { _ = try await answer.value() }
    // A blocked thread, as a request to Android uses, ends with `cancel`.
    let connection = link.begin(ConnectionKind.guest)
    let ended = Task { try await bounded { try await onOwnThread { try connection.wait() } } }
    // Whether this comes before or during the wait makes no difference.
    connection.cancel()
    await #expect(throws: EngineError.closed) { _ = try await ended.value }
    withExtendedLifetime(other) {}
  }

  /// Fewer requests than the limit, but none of the answers is ever read.
  @Test func aPeerThatStopsReadingEndsTheConnection() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let ended = AsyncStream.makeStream(of: EngineError.self)
    let socket = RecordSocket(
      one, stallLimit: .milliseconds(50), onRecord: { _, _ in },
      onEnd: { ended.continuation.yield($0) })
    // More than any socket buffer holds.
    let record = [UInt8](repeating: 0, count: 1 << 20)
    for _ in 0..<8 { try? socket.send(record) }
    var reasons = ended.stream.makeAsyncIterator()
    guard case .noReply = await reasons.next() else {
      Issue.record("The writer would have gone on for ever.")
      return
    }
    withExtendedLifetime(other) {}
  }

  @Test func theLaunchersDeadlineCrossesTheLink() {
    let now = SuspendingClock.now
    func left(_ limit: Duration?) -> Duration? {
      LinkRecord.timeLeft(
        LinkRecord.bytes(of: LinkRequest.guest, id: 1, deadline: limit.map { now + $0 }))
    }
    #expect(left(nil) == nil)
    for limit in [Duration.seconds(20), .seconds(130)] {
      let found = left(limit) ?? .zero
      // Whatever this took so far, and what both sides round off.
      let spent = SuspendingClock.now - now + .milliseconds(30)
      #expect(found <= limit && found >= limit - spent)
    }
    // Whatever a launcher writes, even nothing, no request gets more than usual.
    for value in 0...UInt16.max {
      let bytes = [LinkRecord.version, 4] + [UInt8].littleEndian(value) + [UInt8](repeating: 0, count: 12)
      #expect((LinkRecord.budget(for: .guest, bytes) ?? .seconds(999)) <= LinkLimits.connection)
    }
    // Only a file has no limit, unless its launcher sets one.
    let requests: [LinkRequest] = [
      .freePanels, .panel, .control, .guest, .launch, .deliver(text: nil), .cancelDrop,
    ]
    for request in requests {
      #expect(LinkRecord.budget(for: request, LinkRecord.bytes(of: request, id: 1)) == request.limit)
      #expect(request.limit != nil)
    }
    let file = LinkRequest.importFile(OwnedDescriptor(open("/dev/null", O_RDONLY)))
    #expect(LinkRecord.budget(for: file, LinkRecord.bytes(of: file, id: 1)) == nil)
  }

  /// The deadline has 16 bits and comes round every 655.36 seconds. It is read
  /// correctly if it is less than half of that away. So no request may have a limit of
  /// 327 seconds or more, or the manager would refuse it at once.
  @Test func noLimitIsTooLongForTheDeadline() {
    let farthest = Duration.seconds(327)
    let requests: [LinkRequest] = [
      .freePanels, .panel, .control, .guest, .launch, .deliver(text: nil), .cancelDrop,
    ]
    for request in requests { #expect((request.limit ?? .zero) < farthest) }
    func left(_ limit: Duration) -> Duration {
      LinkRecord.timeLeft(
        LinkRecord.bytes(of: .launch, id: 1, deadline: .now + limit)) ?? .zero
    }
    #expect(left(farthest) > .zero)
    // Half a round further it looks like the past.
    #expect(left(.seconds(500)) == .zero)
  }

  /// The reviewer's case: the time runs out before the work says how to stop it.
  @Test func aLateRegistrationStillStopsTheWork() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let time = ManualTime()
    let held = Mutex<LauncherConnection.Reply?>(nil)
    let manager = LauncherConnection(
      one, later: time.later, onRequest: { _, reply in held.withLock { $0 = reply } }, onEnd: { _ in })
    let link = ManagerLink(other, later: time.later) { _ in }
    atTimeLimit { link.close() }
    let asked = Task { try await link.ask(.launch) }
    while held.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(1)) }
    time.pass(LinkLimits.android - LinkLimits.margin)
    guard case .refused(LinkRefusal.notReady.rawValue) = try await asked.value else {
      Issue.record("The launcher should get the manager's reason.")
      return
    }
    let stopped = Mutex(0)
    let reply = try #require(held.withLock { $0 })
    reply.whenLate { stopped.withLock { $0 += 1 } }
    #expect(stopped.withLock { $0 } == 1)
    withExtendedLifetime(manager) {}
  }

  @Test func workThatWasAnsweredInTimeIsNeverStopped() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let time = ManualTime()
    let stopped = Mutex(0)
    let held = Mutex<LauncherConnection.Reply?>(nil)
    let manager = LauncherConnection(
      one, later: time.later,
      onRequest: { _, reply in
        reply.whenLate { stopped.withLock { $0 += 1 } }
        reply(.done)
        reply.whenLate { stopped.withLock { $0 += 1 } }
        held.withLock { $0 = reply }
      }, onEnd: { _ in })
    let link = ManagerLink(other, later: time.later) { _ in }
    atTimeLimit { link.close() }
    guard case .done = try await link.ask(.launch) else {
      Issue.record("The answer came in time.")
      return
    }
    time.pass(LinkLimits.android)
    #expect(stopped.withLock { $0 } == 0)
    withExtendedLifetime(manager) {}
  }

  @Test func aRequestThatArrivesLateStartsNothing() async throws {
    let seen = Mutex<[String]>([])
    let (one, other) = try OwnedDescriptor.socketPair()
    // No request has this much time, so each is late when it arrives.
    let manager = LauncherConnection(
      one, margin: .seconds(1000),
      onRequest: { request, reply in
        if case .cancelDrop = request { seen.withLock { $0.append("cancel") } }
        if case .launch = request { seen.withLock { $0.append("launch") } }
        reply(.done)
      }, onEnd: { _ in })
    let link = ManagerLink(other, later: ManualTime().later) { _ in }
    atTimeLimit { link.close() }
    // The end of a drop still counts, or its files would go with the next one.
    for request in [LinkRequest.launch, .cancelDrop] {
      guard case .refused(LinkRefusal.notReady.rawValue) = try await link.ask(request) else {
        Issue.record("The launcher should get a reason at once.")
        return
      }
    }
    // It has its answer before the manager sees the request.
    while seen.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
    #expect(seen.withLock { $0 } == ["cancel"])
    withExtendedLifetime(manager) {}
  }

  /// For later versions that keep the rule in `LinkRecord`, here a version 3.
  /// Version 1 didn't, so a launcher or manager of that version only loses the link.
  @Test func aLaterVersionGetsASentenceOfItsOwn() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let manager = LauncherConnection(
      one, onRequest: { _, _ in Issue.record("Another version was served") }, onEnd: { _ in })
    let answers = AsyncStream.makeStream(of: [UInt8].self)
    let later = RecordSocket(
      other, onRecord: { _, record in answers.continuation.yield(record.bytes) }, onEnd: { _ in })
    // One of these has text, which must not be taken for the next request.
    for (id, request) in [(UInt64(1), LinkRequest.deliver(text: "a")), (2, .launch)] {
      var bytes = LinkRecord.bytes(of: request, id: id)
      bytes[0] = 3
      try later.send(bytes)
    }
    var iterator = answers.stream.makeAsyncIterator()
    for id in UInt64(1)...2 {
      let answer = try #require(await iterator.next())
      #expect(answer[1] == LinkRefusal.otherVersion.rawValue && answer.recordID == id)
    }
    // The other way round.
    let (first, second) = try OwnedDescriptor.socketPair()
    let link = ManagerLink(first, later: ManualTime().later) { _ in }
    atTimeLimit { link.close() }
    let laterManager = RecordSocket(
      second, bodyLength: { _ in 0 },
      onRecord: { socket, record throws(EngineError) in
        var bytes = LinkRecord.bytes(of: LinkAnswer.done, id: record.bytes.recordID)
        bytes[0] = 3
        try socket.send(bytes)
      }, onEnd: { _ in })
    guard case .refused(LinkRefusal.otherVersion.rawValue) = try await link.ask(.launch) else {
      Issue.record("The launcher should say that the versions differ.")
      return
    }
    #expect(LinkRefusal.text(for: 25).contains("different versions"))
    withExtendedLifetime((manager, laterManager)) {}
  }

  /// The reviewer's case: the manager's own steps fit one by one, but not
  /// together with everything around them.
  @Test func theManagersReasonArrivesBeforeTheLauncherGivesUp() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let time = ManualTime()
    let stopped = Mutex(false)
    let held = Mutex<LauncherConnection.Reply?>(nil)
    let manager = LauncherConnection(
      one, later: time.later,
      onRequest: { _, reply in
        reply.whenLate { stopped.withLock { $0 = true } }
        held.withLock { $0 = reply }
      }, onEnd: { _ in })
    let link = ManagerLink(other, later: time.later) { _ in }
    atTimeLimit { link.close() }
    let start = SuspendingClock.now
    let asked = link.begin(LinkRequest.launch)
    let hasAnswer = Mutex(false)
    asked.whenFinished { _ in hasAnswer.withLock { $0 = true } }
    while held.withLock({ $0 == nil }) { try await Task.sleep(for: .milliseconds(1)) }
    // One timer is the launcher's own. The manager's is what was left on arrival,
    // less its margin. The rest is rounding on both sides.
    let spent = SuspendingClock.now - start + .milliseconds(30)
    let limits = time.limits.filter { $0 != LinkLimits.android }
    let limit = try #require(limits.first)
    let most = LinkLimits.android - LinkLimits.margin
    #expect(limits.count == 1 && limit <= most && limit >= most - spent)
    time.pass(limit - ManualTime.tick)
    // The refusal goes out right before the work stops, in the same step.
    #expect(!stopped.withLock { $0 } && !hasAnswer.withLock { $0 })
    time.pass(ManualTime.tick)
    #expect(stopped.withLock { $0 })
    guard case .refused(LinkRefusal.notReady.rawValue) = try await asked.value() else {
      Issue.record("The launcher should get the manager's reason.")
      return
    }
    // The late answer of that work does nothing.
    held.withLock { $0 }?(.done)
    withExtendedLifetime(manager) {}
  }

  @Test func anOlderImageUsesTheManagersPort() throws {
    let lease = try #require(WindowLease(display: 2, number: 7))
    #expect(ConnectionRole.guest(of: lease, hasWindowPort: true) == .window(lease))
    #expect(ConnectionRole.guest(of: lease, hasWindowPort: false) == .manager)
    // An error is no answer.
    #expect(ConnectionRole.guest(of: lease, hasWindowPort: nil) == nil)
  }

  @Test func aLauncherCanOnlyHaveSoManyRequestsWaiting() async throws {
    let held = Mutex<[LauncherConnection.Reply]>([])
    let pair = try Pair { _, reply in held.withLock { $0.append(reply) } }
    let answers = AsyncStream.makeStream(of: UInt8.self)
    func post() {
      pair.link.post(.launch) { result in
        if case .success(.refused(let code)) = result { answers.continuation.yield(code) }
        if case .success(.done) = result { answers.continuation.yield(0) }
      }
    }
    for _ in 0...LauncherConnection.waitingLimit { post() }
    var iterator = answers.stream.makeAsyncIterator()
    // Only the one too many is refused, and the others still wait.
    #expect(await iterator.next() == LinkRefusal.tooMany.rawValue)
    #expect(held.withLock { $0.count } == LauncherConnection.waitingLimit)
    // Room again as soon as the answers have gone out.
    for reply in held.withLock({ replies in
      defer { replies = [] }
      return replies
    }) { reply(.done) }
    for _ in 0..<LauncherConnection.waitingLimit { #expect(await iterator.next() == 0) }
    post()
    while held.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
    #expect(held.withLock { $0.count } == 1)
  }

  @Test func everyRefusalSaysWhatToDo() {
    func text(_ result: UInt8) -> String {
      EngineError.connectionRefused(result: result).localizedDescription
    }
    #expect(text(LinkRefusal.tooMany.rawValue).contains("earlier requests"))
    #expect(text(4).contains("Too many connections"))
    // The engine and the manager can each be the first to see a lost panel.
    #expect(text(5) == text(LinkRefusal.noPanel.rawValue))
    #expect(text(24) == "Android isn’t responding. Wait a moment or restart Android to open more windows.")
    for result in UInt8(1)...23 where result != LinkRefusal.locked.rawValue {
      #expect(text(result).contains("again") || [18, 19].contains(result))
      #expect(!text(result).contains("\(result)"))
    }
  }

  /// Otherwise its unread answers would pile up in the manager.
  @Test func aLauncherThatNeverReadsLosesItsLink() async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let ended = AsyncStream.makeStream(of: Void.self)
    let manager = LauncherConnection(
      one,
      onRequest: { _, reply in
        reply(.done)
      }, onEnd: { _ in ended.continuation.finish() })
    let sent = Mutex<UInt64>(0)
    let blocked = AsyncStream.makeStream(of: Void.self)
    // Ends the thread below, which nobody waits for once the test is over.
    atTimeLimit { _ = shutdown(other.descriptor, Int32(SHUT_RDWR)) }
    // It blocks once the socket is full.
    Thread.detachNewThread {
      defer { blocked.continuation.finish() }
      var id: UInt64 = 0
      while true {
        id += 1
        let bytes = LinkRecord.bytes(of: .cancelDrop, id: id)
        #if canImport(Darwin)
          let flags: Int32 = 0
        #else
          let flags = Int32(MSG_NOSIGNAL)
        #endif
        guard send(other.descriptor, bytes, bytes.count, flags) == bytes.count else {
          return sent.withLock { $0 = id }
        }
      }
    }
    for await _ in ended.stream {}
    // Still held here. The end of the link alone has to release the launcher.
    for await _ in blocked.stream {}
    #expect(sent.withLock { $0 } > UInt64(LauncherConnection.waitingLimit))
    withExtendedLifetime(manager) {}
  }

  @Test func aTextTooLongIsNotSent() async throws {
    let pair = try Pair { _, reply in reply(.done) }
    let limit = LinkRecord.maximumText
    guard case .done = try await pair.link.ask(.deliver(text: String(repeating: "a", count: limit)))
    else {
      Issue.record("The longest text was refused.")
      return
    }
    await #expect(throws: EngineError.self) {
      _ = try await pair.link.ask(.deliver(text: String(repeating: "a", count: limit + 1)))
    }
    guard case .done = try await pair.link.ask(.launch) else {
      Issue.record("The link should still work.")
      return
    }
  }
}
