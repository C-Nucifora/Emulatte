import Foundation

/// The manager owns one of these per session. A new watch always gets a fresh ID,
/// even if Android reused the display number after a disconnect.
struct LinkOffers: Sendable {
  struct Source: Sendable, Equatable {
    let session: UUID
    let watch: UInt64
    let display: Int32
  }

  enum End: CaseIterable {
    case focusLost, paused, locked, disconnected, displayReplaced, switchedOff
  }

  let session: UUID
  private var generation: UInt64 = 0
  private var source: Source?
  private var lastSequence: Int64 = 0
  private var pending: (seq: Int64, link: GuestLink)?

  init(session: UUID) { self.session = session }

  /// Called after the owner has checked the lease, focus, lock and sharing choice.
  mutating func begin(display: Int32) -> Source? {
    // Even a failed replacement ends the old watch. Its window may already be gone.
    pending = nil
    source = nil
    guard display > 0, generation < .max else { return nil }
    generation += 1
    source = Source(session: session, watch: generation, display: display)
    lastSequence = 0
    return source
  }

  mutating func offer(_ event: LinkWire.Reply, from sender: Source) -> Bool {
    guard source == sender, case .offer(let seq, let display, let link) = event,
      display == sender.display, link.isWeb, seq > lastSequence else { return false }
    lastSequence = seq
    guard pending == nil else { return false }
    pending = (seq, link)
    return true
  }

  /// A dismissal can arrive after the next question appears on the same watch.
  mutating func dismiss(seq: Int64, from sender: Source) {
    _ = take(seq: seq, from: sender)
  }

  mutating func end(_: End, from sender: Source) {
    guard source == sender else { return }
    pending = nil
    source = nil
  }

  /// Mac UI: when a new watch begins or this returns nil, close the old approval
  /// question and say “This link is no longer available. Open it again in Android.”
  mutating func take(seq: Int64, from sender: Source) -> GuestLink? {
    guard source == sender, pending?.seq == seq else { return nil }
    defer { pending = nil }
    return pending?.link
  }
}
