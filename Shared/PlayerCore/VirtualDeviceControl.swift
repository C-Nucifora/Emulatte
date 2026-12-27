import Foundation

#if os(macOS)
  extension GuestSocket: VirtualDeviceSocket {}

  extension GuestClient {
    /// Lab images only. Creating the client does not connect or request consent.
    @MainActor
    public func virtualDeviceControl() -> VirtualDeviceControl {
      VirtualDeviceControl(
        path: labSocketPath, features: { try? await imageFeatures() }, makeSocket: { try GuestSocket() })
    }
  }
#endif

protocol VirtualDeviceSocket: Sendable {
  func connect(path: String) throws
  func read(_ size: Int) throws -> Data
  func write(_ data: Data) throws
  func cancel()
  var isCancelled: Bool { get }
}

/// One run owns the guest's control socket, including the wait for Android's consent dialog.
/// A new run after lock or disconnect needs a fresh client and explicit opens and launches.
@MainActor
public final class VirtualDeviceControl {
  private enum Connection {
    case idle
    case probing(Task<Set<String>?, Never>)
    case active(any VirtualDeviceSocket)
    case stopped
  }

  private static var owners: Set<String> = []

  private let path: String
  private let features: @Sendable () async -> Set<String>?
  private let makeSocket: @Sendable () throws -> any VirtualDeviceSocket
  private let writes = DispatchQueue(label: "PlayerCore.VirtualDevice.write", qos: .userInteractive)
  private var session = VirtualDeviceSession()
  private var connection = Connection.idle

  init(
    path: String, features: @escaping @Sendable () async -> Set<String>?,
    makeSocket: @escaping @Sendable () throws -> any VirtualDeviceSocket
  ) {
    self.path = path
    self.features = features
    self.makeSocket = makeSocket
  }

  /// Deliver events in order. Start frame attachment separately so the callback can return
  /// promptly. A terminal error follows the final disconnected event. Cancel to abort any I/O.
  public func run(_ receive: @MainActor (VirtualDeviceEvent) -> Void) async throws {
    try Task.checkCancellation()
    if case .stopped = connection { throw VirtualDeviceError.disconnected }
    let owner = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    guard case .idle = connection, Self.owners.insert(owner).inserted else {
      throw VirtualDeviceError.busy
    }
    defer {
      disconnect()
      Self.owners.remove(owner)
      session.disconnect().forEach(receive)
    }

    let probe = Task { [features] in await features() }
    connection = .probing(probe)
    let advertised = await withTaskCancellationHandler {
      await probe.value
    } onCancel: {
      probe.cancel()
    }
    try Task.checkCancellation()
    guard case .probing = connection else { return }
    guard let advertised else { throw VirtualDeviceError.unavailable }
    guard advertised.contains("vdm") else { throw VirtualDeviceError.unsupported }

    do {
      let socket = try makeSocket()
      connection = .active(socket)
      try await withTaskCancellationHandler {
        try await io { [path] in
          try socket.connect(path: path)
          try socket.write(VirtualDeviceRequest(op: "vdm.session").frame())
        }
        while case .active = connection {
          let reply = try await io { try VirtualDeviceReply.read(socket.read) }
          guard !socket.isCancelled else { throw VirtualDeviceError.disconnected }
          let effects = try session.receive(reply)
          write(effects.frames, to: socket)
          for event in effects.events {
            guard case .active = connection else { return }
            receive(event)
            // A resize retires one generation and binds the next in the same reply.
            try Task.checkCancellation()
          }
        }
      } onCancel: {
        socket.cancel()
      }
    } catch {
      try Task.checkCancellation()
      if case .stopped = connection { return }
      throw error as? VirtualDeviceError ?? .disconnected
    }
  }

  public func open(
    window: Int64, package: String, geometry: VirtualWindowGeometry, ime: VirtualIMEPolicy
  ) throws {
    let socket = try activeSocket()
    let frame = try session.open(window: window, package: package, geometry: geometry, ime: ime)
    write([frame], to: socket)
  }

  public func send(_ command: VirtualWindowCommand, to id: VirtualWindowID) throws {
    let socket = try activeSocket()
    write(try session.send(command, to: id), to: socket)
  }

  public func disconnect() {
    switch connection {
    case .probing(let probe): probe.cancel()
    case .active(let socket): socket.cancel()
    case .idle, .stopped: break
    }
    connection = .stopped
  }

  private func activeSocket() throws -> any VirtualDeviceSocket {
    switch connection {
    case .active(let socket) where !socket.isCancelled: return socket
    case .active, .stopped: throw VirtualDeviceError.disconnected
    case .idle, .probing: throw VirtualDeviceError.notReady
    }
  }

  private func write(_ frames: [Data], to socket: any VirtualDeviceSocket) {
    guard !frames.isEmpty else { return }
    writes.async {
      do {
        for frame in frames {
          guard !socket.isCancelled else { return }
          try socket.write(frame)
        }
      } catch {
        // Wake the reader, which owns teardown and the final event.
        socket.cancel()
      }
    }
  }

  private func io<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    let result = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: Result { try work() })
      }
    }
    try Task.checkCancellation()
    return try result.get()
  }
}
