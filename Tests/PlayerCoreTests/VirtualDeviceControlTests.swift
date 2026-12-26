import Foundation
import Synchronization
import Testing
import TestSupport

@testable import PlayerCore

/// Each write unlocks one batch of guest replies. Reads block between batches, as on vsock.
/// The condition protects every mutable field, including the wait predicates.
private final class ControlPeer: VirtualDeviceSocket, @unchecked Sendable {
  private let condition = NSCondition()
  private var connectedPath: String?
  private var requests: [Data] = []
  private var incoming = Data()
  private var cancelled = false
  private let batches: [[String]]
  private let idle: Bool
  private let stallLastWrite: Bool
  private let waiting: @Sendable () -> Void

  init(
    _ batches: [[String]], idle: Bool = false, stallLastWrite: Bool = false,
    waiting: @escaping @Sendable () -> Void = {}
  ) {
    self.batches = batches
    self.idle = idle
    self.stallLastWrite = stallLastWrite
    self.waiting = waiting
  }

  var path: String? { condition.withLock { connectedPath } }
  var sent: [Data] { condition.withLock { requests } }
  var isCancelled: Bool { condition.withLock { cancelled } }

  func connect(path: String) throws {
    condition.withLock { connectedPath = path }
  }

  func write(_ data: Data) throws {
    try condition.withLock {
      let index = requests.count
      guard !cancelled, index < batches.count else { throw POSIXError(.EPIPE) }
      requests.append(data)
      for message in batches[index] {
        let body = Data(message.utf8)
        var length = UInt32(body.count).bigEndian
        incoming += withUnsafeBytes(of: &length) { Data($0) } + body
      }
      condition.broadcast()
      while stallLastWrite && requests.count == batches.count && !cancelled {
        condition.wait()
      }
    }
  }

  func read(_ size: Int) throws -> Data {
    try condition.withLock {
      while incoming.count < size && !cancelled {
        if !idle, requests.count == batches.count { throw POSIXError(.ECONNRESET) }
        waiting()
        condition.wait()
      }
      if cancelled { throw CancellationError() }
      defer { incoming.removeFirst(size) }
      return incoming.prefix(size)
    }
  }

  func cancel() {
    condition.withLock {
      cancelled = true
      condition.broadcast()
    }
  }
}

@MainActor
@Suite("Virtual device control transport", .timeLimit(.minutes(1)))
struct VirtualDeviceControlTests {
  private let path = "/tmp/\(UUID().uuidString)/vsock.sock"
  private let session = UUID()
  private let size = VirtualWindowGeometry(width: 720, height: 1280, density: 300)
  private let pending = #"{"v":1,"ok":true,"event":"pending"}"#
  private let opened = #"{"v":1,"ok":true,"request":1,"window":0,"generation":2,"display":5}"#
  private let locked = #"{"v":1,"ok":false,"error":"locked","code":"locked"}"#

  private var ready: String {
    #"{"v":1,"ok":true,"event":"ready","session":"\#(session.uuidString)","association":4,"device":8}"#
  }

  private func client(_ peer: ControlPeer, features: Set<String>? = ["vdm"]) -> VirtualDeviceControl
  {
    VirtualDeviceControl(path: path, features: { features }, makeSocket: { peer })
  }

  @Test func onlyNegotiatedImagesGetAControlSocket() async {
    for features: Set<String>? in [nil, [], ["VDM", "other"]] {
      let peer = ControlPeer([])
      let control = client(peer, features: features)
      let reason = features == nil ? VirtualDeviceError.unavailable : .unsupported
      await #expect(throws: reason) {
        try await control.run { event in #expect(event == .disconnected) }
      }
      #expect(peer.path == nil && peer.sent.isEmpty)
    }
  }

  @Test func ownsThePathWhileProbingAndReleasesItOnDisconnect() async throws {
    let (started, signal) = AsyncStream.makeStream(of: Void.self)
    let (waiting, finish) = AsyncStream.makeStream(of: Void.self)
    defer { finish.finish() }
    let peer = ControlPeer([[locked]])
    let first = VirtualDeviceControl(
      path: path,
      features: {
        signal.yield()
        for await _ in waiting {}
        return ["vdm"]
      }, makeSocket: { peer })
    let task = Task { try await first.run { _ in } }
    defer { task.cancel() }
    try await bounded { @MainActor in
      var iterator = started.makeAsyncIterator()
      try #require(await iterator.next(isolation: MainActor.shared) != nil)
    }
    let second = client(peer)
    await #expect(throws: VirtualDeviceError.busy) { try await second.run { _ in } }
    let otherPeer = ControlPeer([[locked]])
    let other = VirtualDeviceControl(
      path: path + "-other", features: { ["vdm"] }, makeSocket: { otherPeer })
    await #expect(throws: VirtualDeviceError.locked) { try await other.run { _ in } }
    first.disconnect()
    try await bounded { @MainActor in try await task.value }
    #expect(peer.path == nil)
    await #expect(throws: VirtualDeviceError.locked) { try await second.run { _ in } }
    #expect(peer.path == path)
    #expect(peer.sent.count == 1)
  }

  @Test func readsEventsBetweenRepliesAndWritesCommandsInOrder() async throws {
    let peer = ControlPeer([
      [pending, ready], [opened],
      [
        #"{"v":1,"ok":true,"request":2,"window":0,"generation":2,"display":5}"#,
        #"{"v":1,"ok":true,"event":"top","window":0,"generation":2,"display":5,"package":"app","activity":"A"}"#,
        #"{"v":1,"ok":true,"event":"blocked","window":0,"generation":2,"display":5,"package":"other","activity":"B","ticket":"t"}"#,
      ],
      [
        #"{"v":1,"ok":true,"request":3}"#,
        #"{"v":1,"ok":true,"event":"empty","window":0,"generation":2,"display":5}"#,
      ],
      [#"{"v":1,"ok":true,"request":4,"window":0,"generation":2,"display":5}"#],
    ])
    let control = client(peer)
    var events: [VirtualDeviceEvent] = []
    await #expect(throws: VirtualDeviceError.disconnected) {
      try await control.run { event in
        events.append(event)
        do {
          switch event {
          case .pending:
            #expect(throws: VirtualDeviceError.notReady) {
              try control.open(window: 0, package: "app", geometry: size, ime: .hide)
            }
          case .ready:
            try control.open(window: 0, package: "app", geometry: size, ime: .hide)
          case .bind(let id, _, _):
            try control.send(.bound, to: id)
            try control.send(.launch(activity: "A"), to: id)
          default: break
          }
        } catch {
          Issue.record(error)
          control.disconnect()
        }
      }
    }
    let id = VirtualWindowID(session: session, window: 0, generation: 2)
    #expect(
      events == [
        .pending, .ready(session: session, association: 4, device: 8),
        .bind(id, geometry: size, display: 5), .launched(id),
        .top(id, package: "app", activity: "A"), .blocked(id, package: "other", activity: "B"),
        .empty(id), .retire(id), .closed(id), .disconnected,
      ])
    let messages = try peer.sent.map { frame in
      let size = frame.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
      #expect(frame.count == 4 + size)
      return try #require(
        try JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? NSDictionary)
    }
    #expect(messages.first == ["v": 1, "op": "vdm.session"])
    #expect(
      messages.compactMap { $0["op"] as? String } == [
        "vdm.session", "vdm.open", "vdm.launch", "vdm.dismiss", "vdm.close",
      ])
    #expect(messages.compactMap { $0["request"] as? Int } == [1, 2, 3, 4])
    #expect(peer.isCancelled)
  }

  @Test func terminalFailuresInvalidateLiveWindowsAndNeverReconnect() async {
    for (terminal, expected): ([String], VirtualDeviceError) in [
      ([locked], .locked), ([], .disconnected),
      ([#"{"v":2,"ok":true,"event":"pending"}"#], .invalidReply),
      ([#"{"v":1,"ok":false,"error":"private","detail":"private data"}"#], .refused),
    ] {
      let peer = ControlPeer([[ready], [opened] + terminal])
      let control = client(peer)
      var events: [VirtualDeviceEvent] = []
      await #expect(throws: expected) {
        try await control.run { event in
          events.append(event)
          if case .ready = event {
            do { try control.open(window: 0, package: "app", geometry: size, ime: .local) } catch {
              Issue.record(error)
            }
          }
        }
      }
      let id = VirtualWindowID(session: session, window: 0, generation: 2)
      #expect(events.suffix(2) == [.retire(id), .disconnected])
      #expect(throws: VirtualDeviceError.disconnected) { try control.send(.bound, to: id) }
      await #expect(throws: VirtualDeviceError.disconnected) { try await control.run { _ in } }
      #expect(peer.isCancelled && peer.sent.count == 2)
    }
  }

  @Test func cancellationInterruptsAnIdleRead() async throws {
    let (waiting, signal) = AsyncStream.makeStream(of: Void.self)
    let peer = ControlPeer([[pending]], idle: true, waiting: { signal.yield() })
    let control = client(peer)
    var events: [VirtualDeviceEvent] = []
    let task = Task { try await control.run { events.append($0) } }
    defer {
      task.cancel()
      peer.cancel()
    }
    try await bounded { @MainActor in
      var iterator = waiting.makeAsyncIterator()
      try #require(await iterator.next(isolation: MainActor.shared) != nil)
    }
    task.cancel()
    let result = try await bounded { @MainActor in await task.result }
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(peer.isCancelled)
    #expect(events == [.pending, .disconnected])
  }

  @Test func cancellingDuringRetirementSkipsTheReplacementBind() async throws {
    let resized = #"{"v":1,"ok":true,"request":2,"window":0,"generation":3,"display":5}"#
    let peer = ControlPeer([[ready], [opened], [resized]], idle: true)
    let control = client(peer)
    let original = VirtualWindowID(session: session, window: 0, generation: 2)
    var events: [VirtualDeviceEvent] = []
    let task = Task {
      try await control.run { event in
        events.append(event)
        do {
          switch event {
          case .ready:
            try control.open(window: 0, package: "app", geometry: size, ime: .hide)
          case .bind(original, _, _):
            try control.send(.resize(size), to: original)
          case .retire(original):
            withUnsafeCurrentTask { $0?.cancel() }
          default: break
          }
        } catch {
          Issue.record(error)
          control.disconnect()
        }
      }
    }
    defer {
      task.cancel()
      peer.cancel()
    }
    let result = try await bounded { @MainActor in await task.result }
    #expect(throws: CancellationError.self) { try result.get() }
    let replacement = VirtualWindowID(session: session, window: 0, generation: 3)
    #expect(!events.contains(.bind(replacement, geometry: size, display: 5)))
    #expect(events.last == .disconnected)
    #expect(peer.isCancelled)
  }

  @Test func aStalledWriteCannotDelayLockOrSendQueuedInputAfterwards() async {
    let peer = ControlPeer([[ready], [opened], [locked]], stallLastWrite: true)
    let control = client(peer)
    await #expect(throws: VirtualDeviceError.locked) {
      try await control.run { event in
        do {
          switch event {
          case .ready:
            try control.open(window: 0, package: "app", geometry: size, ime: .hide)
          case .bind(let id, _, _):
            try control.send(.bound, to: id)
            try control.send(.key(.down, keyCode: 29), to: id)
            try control.send(.key(.up, keyCode: 29), to: id)
          default: break
          }
        } catch { Issue.record(error) }
      }
    }
    #expect(peer.isCancelled)
    #expect(peer.sent.count == 3)
  }

  @Test func failedWriteInterruptsTheReader() async {
    let peer = ControlPeer([[ready]], idle: true)
    let control = client(peer)
    await #expect(throws: VirtualDeviceError.disconnected) {
      try await control.run { event in
        if case .ready = event {
          do { try control.open(window: 0, package: "app", geometry: size, ime: .hide) } catch {
            Issue.record(error)
          }
        }
      }
    }
    #expect(peer.isCancelled)
  }
}

#if os(macOS)
  extension VirtualDeviceControlTests {
    @Test nonisolated func usesSeparateGuestSocketsForFeaturesAndControl() async throws {
      let probe = Mutex(true)
      try await withTemporaryFolder { runtime in
        try await withGuest(
          in: runtime, connections: 2,
          script: { guest in
            if probe.withLock({ value in
              defer { value = false }
              return value
            }) {
              try guest.expectRequest(["v": 1, "op": "image.info"])
              try guest.reply(
                #"{"v":1,"ok":true,"image":{"revision":"","payloadSHA256":"","stockBuild":"","#
                  + #""fingerprint":"","release":"17","sdk":"37","type":"userdebug","#
                  + #""securityPatch":"","features":["vdm"]}}"#)
              return
            }
            try guest.expectRequest(["v": 1, "op": "vdm.session"])
            try guest.reply(
              #"{"v":1,"ok":true,"event":"ready","session":"e65c1ce5-40eb-4562-8717-9967dff190b8","#
                + #""association":12,"device":3}"#)
            try guest.expectRequest([
              "v": 1, "op": "vdm.open", "request": 1, "window": 42, "package": "org.test",
              "width": 720, "height": 1280, "density": 300, "mode": "cpu", "ime": "hide",
            ])
            try guest.reply(
              #"{"v":1,"ok":true,"request":1,"window":42,"generation":7,"display":19}"#)
            try guest.expectRequest([
              "v": 1, "op": "vdm.launch", "request": 2, "window": 42, "generation": 7,
              "activity": "org.test.Main",
            ])
            try guest.reply(
              #"{"v":1,"ok":true,"request":2,"window":42,"generation":7,"display":19}"#)
            try guest.waitForClose()
          },
          test: { client in
            let control = await client.virtualDeviceControl()
            try await control.run { event in
              do {
                switch event {
                case .ready:
                  try control.open(
                    window: 42, package: "org.test",
                    geometry: .init(width: 720, height: 1280, density: 300), ime: .hide)
                case .bind(let id, _, _):
                  try control.send(.bound, to: id)
                  try control.send(.launch(activity: "org.test.Main"), to: id)
                case .launched: control.disconnect()
                default: break
                }
              } catch {
                Issue.record(error)
                control.disconnect()
              }
            }
          })
      }
    }
  }
#endif
