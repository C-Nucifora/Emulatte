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
  public enum Kind: UInt32, Sendable {
    /// A launcher's private link.
    case link = 1
    /// What `--diagnostics` can say about the engine. Data, and never a way in.
    case report = 2
  }

  /// One process that asks. Dropping this refuses it, but `refuse` also says why.
  public final class Request: Sendable {
    public let peer: audit_token_t
    public let kind: Kind
    private let reply: Mutex<mach_port_t?>
    private let onRefusal: @Sendable (LinkFault) -> Void

    fileprivate init(
      _ request: PlayerConnectionRequest, kind: Kind,
      onRefusal: @escaping @Sendable (LinkFault) -> Void
    ) {
      self.onRefusal = onRefusal
      self.kind = kind
      peer = request.peer
      reply = Mutex(request.reply)
    }

    /// Hands over the link, once. False if the process has gone.
    public func accept(_ link: OwnedDescriptor) -> Bool {
      guard let reply = take() else { return false }
      guard player_connections_answer(reply, link.descriptor) else {
        onRefusal(.launcherGone)
        return false
      }
      return true
    }

    /// Does nothing after an answer. Without a reason, `onRefusal` doesn't hear of it.
    public func refuse(_ reason: LinkFault?) {
      guard let reply = take() else { return }
      // First, so that the reason is known when the other side hears of it.
      if let reason { onRefusal(reason) }
      mach_port_deallocate(mach_task_self_, reply)
    }

    private func take() -> mach_port_t? {
      reply.withLock { reply in
        defer { reply = nil }
        return reply
      }
    }

    deinit { refuse(.unexplained) }
  }

  /// New for every run. A changed name can only lead to a refusal.
  public let name: String
  let port: mach_port_t
  private let source: any DispatchSourceMachReceive

  /// Calls the handler on a private queue, so a check may take its time there.
  /// `onRefusal` hears on any thread why a process got no answer, once for each request.
  public init(
    onRefusal: @escaping @Sendable (LinkFault) -> Void = { _ in },
    onRequest: @escaping @Sendable (Request) -> Void
  ) throws {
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
        if let kind = Kind(rawValue: next.kind) {
          onRequest(Request(next, kind: kind, onRefusal: onRefusal))
        } else {
          mach_port_deallocate(mach_task_self_, next.reply)
        }
      }
    }
    source.setCancelHandler { player_connections_close(port) }
    source.activate()
  }

  deinit { source.cancel() }

  /// Asks for a link and waits for the manager, so don't call this on the main
  /// thread. The manager's exit ends the wait at once, and `limit` ends it for one
  /// that stalls. `isManager` checks the process that answered.
  public static func connect(
    to name: String, for kind: Kind = .link, within limit: Duration,
    isManager: (audit_token_t) -> Bool
  ) throws -> OwnedDescriptor {
    var manager = audit_token_t()
    let descriptor = player_connections_ask(
      name, kind.rawValue, UInt32(max(1, limit / .milliseconds(1))), &manager)
    if descriptor == PLAYER_CONNECTIONS_TIMED_OUT { throw TransferError.timedOut }
    guard descriptor >= 0 else { throw EngineError.disconnected }
    let link = OwnedDescriptor(descriptor)
    guard isManager(manager) else { throw EngineError.untrustedPeer }
    return link
  }
}
