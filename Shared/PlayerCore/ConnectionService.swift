import ConnectionBroker
import Darwin
import Dispatch
import EngineClient
import Foundation
import Synchronization

/// Where launchers ask the manager for their private link.
///
/// The name says nothing about who may ask, and anyone can read it. The kernel
/// says which process a request comes from, and the handler checks that process.
public final class ConnectionService: Sendable {
  /// One process that asks. Dropping this refuses it.
  public final class Request: Sendable {
    public let peer: audit_token_t
    private let reply: Mutex<mach_port_t?>

    fileprivate init(_ request: PlayerConnectionRequest) {
      peer = request.peer
      reply = Mutex(request.reply)
    }

    /// Hands over the link, once. False if the process has gone.
    public func accept(_ link: OwnedDescriptor) -> Bool {
      guard let reply = take() else { return false }
      return player_connections_answer(reply, link.descriptor)
    }

    private func take() -> mach_port_t? {
      reply.withLock { reply in
        defer { reply = nil }
        return reply
      }
    }

    deinit { if let reply = take() { mach_port_deallocate(mach_task_self_, reply) } }
  }

  private static let linkKind: UInt32 = 1

  /// New for every run. A changed name can only lead to a refusal.
  public let name: String
  let port: mach_port_t
  private let source: any DispatchSourceMachReceive

  /// Calls the handler on a private queue, so a check may take its time there.
  public init(onRequest: @escaping @Sendable (Request) -> Void) throws {
    name = "\(PlayerPaths.identifier).connections.\(UUID().uuidString)"
    let port = player_connections_open(name)
    guard port != mach_port_t(MACH_PORT_NULL) else {
      throw PlayerError("Emulatte could not open its connection service.")
    }
    self.port = port
    source = DispatchSource.makeMachReceiveSource(
      port: port, queue: DispatchQueue(label: "ConnectionService", qos: .userInitiated))
    source.setEventHandler {
      var next = PlayerConnectionRequest()
      while player_connections_next(port, &next) {
        let request = Request(next)
        if next.kind == Self.linkKind { onRequest(request) }
      }
    }
    source.setCancelHandler { player_connections_close(port) }
    source.activate()
  }

  deinit { source.cancel() }

  /// Asks for a link and waits for the manager, so don't call this on the main
  /// thread. `isManager` checks the process that answered.
  public static func connect(
    to name: String, isManager: (audit_token_t) -> Bool
  ) throws -> OwnedDescriptor {
    var manager = audit_token_t()
    let descriptor = player_connections_ask(name, linkKind, &manager)
    guard descriptor >= 0 else { throw EngineError.disconnected }
    let link = OwnedDescriptor(descriptor)
    guard isManager(manager) else { throw EngineError.untrustedPeer }
    return link
  }
}
