#if canImport(Darwin)
  import Darwin
#else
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

  /// Connects by name and checks who answers.
  public init(socketPath: String) throws(EngineError) {
    descriptor = try LineSocket.connect(to: socketPath)
    isPassed = false
    #if canImport(Darwin)
      guard EnginePeer.accepts(descriptor) else {
        Darwin.close(descriptor)
        throw .untrustedPeer
      }
    #endif
  }
}

/// Hands out connections to an engine that has no named sockets.
public protocol ConnectionSource: AnyObject, Sendable {
  /// In a launcher this waits for the manager, so don't call it on the main thread.
  func open(_ kind: ConnectionKind) throws(EngineError) -> OwnedDescriptor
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
    case .passed(let source): return EngineConnection(passed: try source.open(kind).take() ?? -1)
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
  /// A connection for the manager itself.
  public func open(_ kind: ConnectionKind) throws(EngineError) -> OwnedDescriptor {
    try open(kind, as: .manager)
  }
}
