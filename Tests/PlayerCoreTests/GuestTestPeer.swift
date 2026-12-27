#if os(macOS)
  import Darwin
  import EngineClient
  import Foundation
  import Synchronization
  import Testing
  import TestSupport

  @testable import PlayerCore

  /// Give a scripted reply its turn before the deadline. Check the actual
  /// duration but keep this request's clock still, since a busy test runner
  /// can take longer than the guest gets. A missing reply still fails through
  /// bounded, which cancels the request but cannot stop a stuck peer itself.
  func beforeDeadline<Value: Sendable>(
    _ expected: Duration, _ request: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    let deadline = ManualDeadline()
    defer { #expect(deadline.limit == expected) }
    return try await bounded {
      try await QueueDeadline.$schedule.withValue(deadline.schedule) { try await request() }
    }
  }

  /// Plays the guest for one connection while `test` drives the real client.
  ///
  /// `script` starts after the CONNECT handshake and runs on its own thread, outside
  /// the current test. Report its failures by throwing, not with `#expect`. The
  /// connection closes when it returns. Give each suite a time limit, because
  /// cancelling the test is what releases a script that never finishes.
  func withGuest(
    handshake: String = "OK 1024\n",
    script: @escaping @Sendable (GuestConnection) throws -> Void,
    test: (GuestClient) async throws -> Void
  ) async throws {
    try await withTemporaryFolder { runtime in
      try await withGuest(in: runtime, handshake: handshake, script: script, test: test)
    }
  }

  /// Serves this many connections in turn from a folder that the caller owns, so
  /// one client can outlive a guest that comes and goes.
  func withGuest(
    in runtime: URL, connections: Int = 1, handshake: String = "OK 1024\n",
    script: @escaping @Sendable (GuestConnection) throws -> Void,
    test: (GuestClient) async throws -> Void
  ) async throws {
    let client = GuestClient(runtime: runtime)
    let path = runtime.appending(path: "vsock.sock").path
    let listener = try GuestListener(path: path)
    defer { unlink(path) }
    try await withTaskCancellationHandler {
      async let served: Void = listener.serve(connections, handshake: handshake, script: script)
      do {
        try await test(client)
      } catch {
        listener.stop()
        // The script's failure usually explains the client's.
        do { try await served } catch { Issue.record(error, "The fake guest failed.") }
        throw error
      }
      listener.wake()
      try await served
    } onCancel: {
      listener.stop()
    }
  }

#else
  import Foundation
  import Testing
#endif

  func withTemporaryFolder(_ test: (URL) async throws -> Void) async throws {
    let files = FileManager.default
    // A full UUID would push the guest's socket path past macOS's 103-byte limit.
    let folder = files.temporaryDirectory.appending(
      path: "guest-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try files.createDirectory(
      at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
      do { try files.removeItem(at: folder) } catch { Issue.record(error) }
    }
    try await test(folder)
  }

#if os(macOS)
  /// GuestError isn't Equatable, so compare the case names and associated values.
  func expectError(
    _ expected: any Error, sourceLocation: SourceLocation = #_sourceLocation,
    from work: () async throws -> Void
  ) async {
    do {
      try await work()
      Issue.record("Expected \(expected), but nothing was thrown.", sourceLocation: sourceLocation)
    } catch {
      #expect(
        String(describing: error) == String(describing: expected), sourceLocation: sourceLocation)
    }
  }

  struct GuestPeerError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  /// The guest's end of an accepted connection.
  final class GuestConnection: Sendable {
    private let descriptor: Int32

    fileprivate init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { Darwin.close(descriptor) }

    fileprivate func disconnect() { _ = shutdown(descriptor, SHUT_RDWR) }

    func read(_ count: Int) throws -> Data {
      var data = Data(count: count)
      try data.withUnsafeMutableBytes { bytes in
        var received = 0
        while received < bytes.count {
          let result = recv(
            descriptor, bytes.baseAddress! + received, bytes.count - received, 0)
          if result < 0, errno == EINTR { continue }
          guard result != 0 else {
            throw GuestPeerError("The client closed after \(received) of \(bytes.count) bytes.")
          }
          guard result > 0 else { throw posixError() }
          received += result
        }
      }
      return data
    }

    /// Sends raw bytes, for replies that break the framing.
    func write(_ data: Data) throws {
      try data.withUnsafeBytes { bytes in
        var sent = 0
        while sent < bytes.count {
          let result = send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
          if result < 0, errno == EINTR { continue }
          guard result > 0 else { throw posixError() }
          sent += result
        }
      }
    }

    /// Sends a big-endian length, then `body`. An empty body ends a file transfer.
    func writeFrame(_ body: Data) throws {
      var size = UInt32(body.count).bigEndian
      try write(withUnsafeBytes(of: &size) { Data($0) } + body)
    }

    func reply(_ json: String) throws { try writeFrame(Data(json.utf8)) }

    func request() throws -> NSDictionary {
      let size = try read(4).reduce(0) { ($0 << 8) | Int($1) }
      let body = try read(size)
      guard let request = try JSONSerialization.jsonObject(with: body) as? NSDictionary else {
        throw GuestPeerError("Not an object: \(String(decoding: body, as: UTF8.self)).")
      }
      return request
    }

    /// Reads one request and requires exactly these fields. JSON key order is unspecified.
    func expectRequest(_ expected: [String: Any]) throws {
      let request = try self.request()
      guard request == NSDictionary(dictionary: expected) else {
        throw GuestPeerError("Expected \(expected), got \(request).")
      }
    }

    /// Blocks until the client hangs up. Any further bytes are an error.
    func waitForClose() throws {
      var byte: UInt8 = 0
      while true {
        let result = recv(descriptor, &byte, 1, 0)
        if result == 0 || (result < 0 && errno == ECONNRESET) { return }
        if result < 0, errno == EINTR { continue }
        guard result > 0 else { throw posixError() }
        throw GuestPeerError("The client sent unexpected data.")
      }
    }
  }

  final class GuestListener: Sendable {
    private struct State {
      var connection: GuestConnection?
      var stopped = false
    }

    private let path: String
    private let descriptor: Int32
    private let state = Mutex(State())

    init(path: String) throws {
      let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { throw posixError() }
      do {
        // Accepted sockets inherit this. Setting it on them fails once the client has gone.
        var enabled: Int32 = 1
        guard
          setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
            socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
          try withAddress(path, { Darwin.bind(descriptor, $0, $1) }) == 0,
          listen(descriptor, 2) == 0
        else { throw posixError() }
      } catch {
        Darwin.close(descriptor)
        throw error
      }
      self.path = path
      self.descriptor = descriptor
    }

    deinit { Darwin.close(descriptor) }

    /// A dedicated thread keeps waiting guests from using up the dispatch threads
    /// that the clients under test need.
    func serve(
      _ connections: Int, handshake: String,
      script: @escaping @Sendable (GuestConnection) throws -> Void
    ) async throws {
      try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread {
          continuation.resume(
            with: Result {
              for _ in 0..<connections { try self.run(handshake: handshake, script: script) }
            })
        }
      }
    }

    /// Unblocks `accept` if the client never connected. Otherwise it has no effect.
    func wake() {
      let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else { return }
      _ = try? withAddress(path) { Darwin.connect(descriptor, $0, $1) }
      Darwin.close(descriptor)
    }

    /// Ends the script's pending read or write as well.
    func stop() {
      state.withLock {
        $0.stopped = true
        $0.connection?.disconnect()
      }
      wake()
    }

    private func run(handshake: String, script: (GuestConnection) throws -> Void) throws {
      var accepted: Int32
      repeat {
        accepted = accept(descriptor, nil, nil)
      } while accepted < 0 && errno == EINTR
      guard accepted >= 0 else { throw posixError() }
      let connection = GuestConnection(descriptor: accepted)
      state.withLock {
        $0.connection = connection
        if $0.stopped { connection.disconnect() }
      }
      defer { state.withLock { $0.connection = nil } }

      let greeting = Data("CONNECT 5701\n".utf8)
      guard try connection.read(greeting.count) == greeting else {
        throw GuestPeerError("The client didn't ask for port 5701.")
      }
      try connection.write(Data(handshake.utf8))
      try script(connection)
    }
  }

  private func withAddress<T>(
    _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
  ) throws -> T {
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
      throw GuestPeerError("The socket path is longer than 103 bytes: \(path)")
    }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    return withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, size) }
    }
  }

  private func posixError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
#endif
