#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Synchronization
import Testing

@testable import EngineClient

/// A launcher that was taken over could otherwise open link after link, each with
/// connections that the manager has to hold.
@Suite("One link for each launcher", .timeLimit(.minutes(1)), .endsAtTimeLimit)
struct LauncherLinksTests {
  /// A real link, with a launcher that asks for connections and never confirms.
  private final class Link: LauncherLink {
    let process: pid_t
    private let manager: LauncherConnection
    private let launcher: RecordSocket
    private let far: AsyncStream<OwnedDescriptor>
    private let ends: AsyncStream<EngineError>
    private let answers: AsyncStream<UInt8>

    init(_ process: pid_t) throws {
      self.process = process
      let (one, other) = try OwnedDescriptor.socketPair()
      let (far, made) = AsyncStream.makeStream(of: OwnedDescriptor.self)
      let (ends, end) = AsyncStream.makeStream(of: EngineError.self)
      let (answers, answer) = AsyncStream.makeStream(of: UInt8.self)
      (self.far, self.ends, self.answers) = (far, ends, answers)
      manager = LauncherConnection(
        one, later: ManualTime().later,
        onRequest: { request, reply in
          guard case .guest = request else { return reply(.done) }
          guard let (near, there) = try? OwnedDescriptor.socketPair() else { return }
          made.yield(there)
          reply(.connection(near))
        }, onEnd: {
          end.yield($0)
          end.finish()
        })
      launcher = RecordSocket(
        other,
        onRecord: { _, record in
          for descriptor in record.descriptors { descriptor.close() }
          answer.yield(record.bytes[1])
        }, onEnd: { _ in answer.finish() })
      atTimeLimit { [manager, launcher] in
        manager.close()
        launcher.close()
      }
    }

    func close() { manager.close() }

    /// Whether the manager still answers here.
    func answersRequests() async throws -> Bool {
      do { try launcher.send(LinkRecord.bytes(of: .launch, id: 1)) } catch { return false }
      for await result in answers { return result == 0 }
      try Task.checkCancellation()
      return false
    }
    /// The far end of a connection that the manager has to keep.
    func takeConnection() async throws -> OwnedDescriptor {
      try launcher.send(LinkRecord.bytes(of: .guest, id: 2))
      for await _ in answers { break }
      for await end in far { return end }
      throw EngineError.closed
    }
    @discardableResult
    func untilItEnds() async throws -> EngineError? {
      var reason: EngineError?
      for await end in ends { reason = end }
      try Task.checkCancellation()
      return reason
    }
    func leave() { launcher.close() }
    func breakRules() throws { try launcher.send([UInt8](repeating: 0xff, count: RecordSocket.size)) }
  }

  @Test func aSecondLinkEndsTheFirstWithAllItHeld() async throws {
    let links = LauncherLinks<Link>()
    let first = try Link(100)
    let other = try Link(200)
    #expect(links.open(first, number: links.next()))
    #expect(links.open(other, number: links.next()))
    let held = try await first.takeConnection()
    var byte: UInt8 = 0
    #expect(recv(held.descriptor, &byte, 1, Int32(MSG_DONTWAIT)) == -1 && errno == EAGAIN)

    let second = try Link(100)
    #expect(links.open(second, number: links.next()))
    try await first.untilItEnds()
    let count = try await onOwnThread(endedBy: held.descriptor) {
      var byte: UInt8 = 0
      return read(held.descriptor, &byte, 1)
    }
    #expect(count == 0)
    #expect(try await second.answersRequests())
    #expect(try await other.answersRequests())
  }

  /// A launcher closes its link before it asks for the next. The manager can hear of
  /// that end after the new link is there.
  @Test func openingAgainAfterClosingIsUndisturbed() async throws {
    let links = LauncherLinks<Link>()
    let first = try Link(100)
    #expect(links.open(first, number: links.next()))
    first.close()
    try await first.untilItEnds()
    let second = try Link(100)
    #expect(links.open(second, number: links.next()))
    links.ended(first)
    #expect(try await second.answersRequests())
    // The news of an older process with this number comes late.
    links.close(process: 100) { _ in false }
    #expect(try await second.answersRequests())
    // Still known, or nothing would close it when its process exits.
    links.close(process: 100) { $0 === second }
    try await second.untilItEnds()
  }

  /// A launcher gives up on a request and asks again. The manager checks both at the
  /// same time, and the check of the first can take longer.
  @Test func aLateCheckDoesNotEndTheNewerLink() async throws {
    let links = LauncherLinks<Link>()
    let (early, late) = (links.next(), links.next())
    let newer = try Link(100)
    #expect(links.open(newer, number: late))
    #expect(!links.open(try Link(100), number: early))
    #expect(try await newer.answersRequests())
  }

  /// The log has one line for each link that the manager ended, with the reason.
  @Test func theManagerSaysWhyItEndedALink() async throws {
    let faults = Mutex<[LinkFault]>([])
    let links = LauncherLinks<Link>(onFault: { fault in faults.withLock { $0.append(fault) } })
    func news() -> [LinkFault] {
      faults.withLock { faults in
        defer { faults = [] }
        return faults
      }
    }
    let first = try Link(100)
    #expect(links.open(first, number: links.next()))
    let second = try Link(100)
    #expect(links.open(second, number: links.next()))
    #expect(news() == [.newerLink])
    // Its connection reports the same end later.
    links.ended(first, try #require(try await first.untilItEnds()))
    #expect(news().isEmpty)

    try second.breakRules()
    links.ended(second, try #require(try await second.untilItEnds()))
    #expect(news() == [.brokenRules])

    // A launcher that quits is no news.
    let third = try Link(100)
    #expect(links.open(third, number: links.next()))
    third.leave()
    links.ended(third, try #require(try await third.untilItEnds()))
    #expect(news().isEmpty)

    let last = try Link(100)
    #expect(links.open(last, number: links.next()))
    links.closeAll()
    links.ended(last, try #require(try await last.untilItEnds()))
    #expect(news() == [.androidStopped])
  }

  @Test func theEndOfAndroidEndsEveryLink() async throws {
    let links = LauncherLinks<Link>()
    let all = [try Link(100), try Link(200)]
    for link in all { #expect(links.open(link, number: links.next())) }
    links.closeAll()
    for link in all { try await link.untilItEnds() }
  }
}
