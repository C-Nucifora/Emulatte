import Darwin
import Foundation
import PlayerCore

/// A directory change is only a hint. Read the private record again after atomic replacement.
private final class SessionChanges {
  private let source: any DispatchSourceFileSystemObject

  init?(_ changed: @escaping @Sendable () -> Void) {
    let fd = open(PlayerPaths.support.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
    guard fd >= 0 else { return nil }
    source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
    source.setEventHandler(handler: changed)
    source.setCancelHandler { close(fd) }
    source.activate()
  }

  deinit { source.cancel() }
}

@MainActor
final class AccessibilityGrant {
  private var changes: SessionChanges?
  private let read: () -> (session: UUID, grant: UUID?)?
  private var watching = true
  private var session: UUID?
  private(set) var current: UUID?
  var changed: () -> Void = {}

  init(session: UUID? = nil, read: @escaping () -> (session: UUID, grant: UUID?)?) {
    self.session = session
    self.read = read
  }

  convenience init(guest: GuestClient, session: UUID?) {
    self.init(session: session) {
      guard let record = SessionRecord.current(), record.guest.socketPath == guest.socketPath else {
        return nil
      }
      return (record.id, record.accessibilityGrant)
    }
    changes = SessionChanges { [weak self] in
      Task { @MainActor in self?.refresh() }
    }
    watching = changes != nil
    refresh()
  }

  /// Bind once to the manager's published session ID. Before publication, never accept a grant.
  func sessionPublished(_ id: UUID) {
    guard session == nil else { return }
    session = id
    refresh()
  }

  private func validated() -> UUID? {
    guard watching, let session, let record = read(), record.session == session else { return nil }
    return record.grant
  }

  func refresh() {
    let next = validated()
    guard next != current else { return }
    current = next
    changed()
  }

  /// Called from stream and action tasks, never from a synchronous AX getter.
  func allows(_ grant: UUID) -> Bool {
    grant == current && grant == validated()
  }
}
