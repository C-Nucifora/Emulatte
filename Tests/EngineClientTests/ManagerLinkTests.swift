#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import Foundation
import Synchronization
import Testing

@testable import EngineClient

// A descriptor that nobody closes would otherwise hang the whole run.
@Suite("Private link", .timeLimit(.minutes(1)))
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
      manager = LauncherConnection(one, onRequest: answer) { ended.yield("manager") }
      link = ManagerLink(other) { _ in ended.yield("launcher") }
    }
  }

  /// A manager's end on a bare socket, for requests that no launcher makes.
  private func ends(after bytes: [UInt8], passing passed: OwnedDescriptor? = nil) async throws {
    let (one, other) = try OwnedDescriptor.socketPair()
    let asked = Mutex(0)
    let ended = AsyncStream.makeStream(of: Void.self)
    let manager = LauncherConnection(
      one, onRequest: { _, _ in asked.withLock { $0 += 1 } },
      onEnd: { ended.continuation.finish() })
    let client = RecordSocket(other, onRecord: { _, _ in }, onEnd: { _ in })
    try client.send(bytes, passing: passed)
    for await _ in ended.stream {}
    #expect(asked.withLock { $0 } == 0)
    manager.close()
    client.close()
  }

  @Test func requestsHaveTheAgreedBytes() {
    #expect(
      LinkRecord.bytes(of: .deliver(text: "hé"), id: 0x0102)
        == [1, 7, 0, 0, 3, 0, 0, 0, 2, 1, 0, 0, 0, 0, 0, 0] + Array("hé".utf8))
    #expect(
      LinkRecord.bytes(of: .panels([1, 9]), id: 1)
        == [1, 0, 2, 2, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0])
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
    let own = try await Task.detached { try pair.link.open(.guest) }.value
    let other = try #require(far.withLock { $0 })
    #expect(write(other.descriptor, "x", 1) == 1)
    var byte: UInt8 = 0
    #expect(read(own.descriptor, &byte, 1) == 1)
    #expect(byte == UInt8(ascii: "x"))
    #expect(fcntl(own.descriptor, F_GETFD) & FD_CLOEXEC != 0)
    await #expect(throws: EngineError.connectionRefused(result: 20)) {
      try await Task.detached { try pair.link.open(.control) }.value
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
    [2, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // Version
    [1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // Kinds
    [1, 9, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],
    [1, 1, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // Reserved
    [1, 1, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // Text without a drop
    [1, 7, 0, 0, 1, 0, 16, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // More than 1 MiB
    [1, 7, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0xff],  // Not UTF-8
    [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],  // No number
    [1, 6, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0],  // No file
  ] as [[UInt8]])
  func aWrongRequestEndsTheLink(bytes: [UInt8]) async throws { try await ends(after: bytes) }

  @Test func anUnexpectedDescriptorEndsTheLink() async throws {
    try await ends(
      after: LinkRecord.bytes(of: .launch, id: 1), passing: OwnedDescriptor(open("/dev/null", O_RDONLY)))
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
    for result in UInt8(1)...22 where result != LinkRefusal.locked.rawValue {
      #expect(text(result).contains("again") && !text(result).contains("\(result)"))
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
      }, onEnd: { ended.continuation.finish() })
    let sent = Mutex<UInt64>(0)
    let blocked = AsyncStream.makeStream(of: Void.self)
    // It blocks once the socket is full, so not on Swift's own threads.
    DispatchQueue.global().async {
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
