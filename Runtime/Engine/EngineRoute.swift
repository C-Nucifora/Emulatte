#if canImport(Darwin)
  import Darwin
  import Dispatch
#else
  @preconcurrency import Dispatch
  import Glibc
#endif

/// A connected socket. Whoever gets it has to close it.
public struct EngineConnection: Sendable {
  public let descriptor: Int32
  /// Made by the manager and passed to the engine, not connected by name.
  public let isPassed: Bool

  /// A connection from the engine's channel or from the manager. It came from a
  /// process that was already checked, so there is nobody else to check here.
  public init(passed descriptor: Int32) {
    self.descriptor = descriptor
    isPassed = true
  }

  init(taking owned: OwnedDescriptor) throws(EngineError) {
    guard let descriptor = owned.take() else { throw .closed }
    self.init(passed: descriptor)
  }

  /// Connects by name and checks who answers.
  public init(socketPath: String) throws(EngineError) {
    descriptor = try LineSocket.connect(to: socketPath)
    isPassed = false
    #if canImport(Darwin)
      guard EnginePeer.accepts(descriptor) else {
        close()
        throw .untrustedPeer
      }
    #endif
  }

  /// For whoever has it and can't use it.
  func close() {
    #if canImport(Darwin)
      Darwin.close(descriptor)
    #else
      Glibc.close(descriptor)
    #endif
  }
}

/// Hands out connections to an engine that has no named sockets.
public protocol ConnectionSource: AnyObject, Sendable {
  /// Doesn't block. In a launcher the manager answers later, and the caller can
  /// give up before that.
  func begin(_ kind: ConnectionKind) -> Pending<OwnedDescriptor>
}

/// How this process reaches the running engine.
public enum EngineRoute: Sendable {
  /// One socket, for tools that are told which one to use.
  case socket(String)
  /// The folder with the named sockets of a development engine.
  case runtime(String)
  /// The engine's channel in the manager, or the link to the manager in a launcher.
  case passed(any ConnectionSource)

  public func open(_ kind: ConnectionKind) throws(EngineError) -> EngineConnection {
    switch self {
    case .socket(let path): return try EngineConnection(socketPath: path)
    case .runtime(let folder):
      let name = kind == .control ? "control.sock" : "vsock.sock"
      return try EngineConnection(socketPath: "\(folder)/\(name)")
    // In a launcher this waits for the manager, so not on the main thread.
    case .passed(let source): return try EngineConnection(taking: source.begin(kind).wait())
    }
  }
}

extension EngineRoute {
  /// Opens a connection off the caller's thread, for the main actor in a launcher.
  public func connect(_ kind: ConnectionKind) async throws -> EngineConnection {
    if case .passed(let source) = self {
      return try EngineConnection(taking: try await source.begin(kind).value())
    }
    return try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        do throws(EngineError) {
          continuation.resume(returning: try open(kind))
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}

extension EngineRoute: Hashable {
  public static func == (one: Self, other: Self) -> Bool {
    switch (one, other) {
    case (.socket(let one), .socket(let other)): one == other
    case (.runtime(let one), .runtime(let other)): one == other
    case (.passed(let one), .passed(let other)): one === other
    default: false
    }
  }

  public func hash(into hasher: inout Hasher) {
    switch self {
    case .socket(let path), .runtime(let path): hasher.combine(path)
    case .passed(let source): hasher.combine(ObjectIdentifier(source))
    }
  }
}

extension EngineChannel: ConnectionSource {
  /// A connection for the manager itself. It works at once, because what is
  /// written before the engine accepts is read later.
  public func begin(_ kind: ConnectionKind) -> Pending<OwnedDescriptor> {
    let pending = Pending<OwnedDescriptor>()
    do throws(EngineError) {
      pending.finish(.success(try open(kind, as: .manager)))
    } catch {
      pending.finish(.failure(error))
    }
    return pending
  }

  /// Waits until the engine takes connections. That can take long on a first
  /// start, which is no failure.
  public func connected(_ kind: ConnectionKind) async throws -> EngineConnection {
    let answer = AsyncThrowingStream.makeStream(of: Void.self)
    let own = try open(kind, as: .manager) { result in
      switch result {
      case .success: answer.continuation.finish()
      case .failure(let error): answer.continuation.finish(throwing: error)
      }
    }
    for try await _ in answer.stream {}
    try Task.checkCancellation()
    guard let descriptor = own.take() else { throw EngineError.closed }
    return EngineConnection(passed: descriptor)
  }
}
