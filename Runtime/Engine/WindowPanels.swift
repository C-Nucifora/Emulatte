/// Which launcher has which panel, in the manager.
///
/// macOS frees a launcher's lock as soon as the launcher ends, so another one can
/// take the same panel before anything of the first is closed. This keeps the
/// second one waiting until the engine has ended every connection of the first.
public actor WindowPanels<Link: Hashable & Sendable> {
  private struct Holder {
    let link: Link
    let lease: WindowLease
    /// Set once the lease is over. It finishes when the panel is free again.
    var ending: Task<Void, Never>?
  }

  private var holders: [Int: Holder] = [:]
  private var closed: Set<Link> = []
  private var lastNumber: UInt32 = 0
  private let release: @Sendable (WindowLease) async -> Void

  /// `release` ends the lease in the engine and unplugs the panel if the
  /// launcher didn't. The panel is free once it returns.
  public init(release: @escaping @Sendable (WindowLease) async -> Void) { self.release = release }

  /// Fixes the panel for the life of the link. The caller has checked that the
  /// launcher holds its lock. Nil if the link has another panel, or has closed.
  public func fix(_ display: Int, for link: Link) async -> WindowLease? {
    while true {
      guard !closed.contains(link) else { return nil }
      if let own = lease(of: link) { return own.display == display ? own : nil }
      guard let holder = holders[display] else { break }
      // The lock changed hands, so the old window is over even if its exit has
      // not been noticed yet.
      await end(holder)
    }
    lastNumber += 1
    guard let lease = WindowLease(display: display, number: lastNumber) else { return nil }
    holders[display] = Holder(link: link, lease: lease)
    return lease
  }

  /// The lease to name in every record for this link. Nil once it is over.
  public func lease(of link: Link) -> WindowLease? {
    holders.values.first { $0.link == link && $0.ending == nil }?.lease
  }

  /// The link has closed or its launcher has exited. Returns once its panel is free.
  public func close(_ link: Link) async {
    closed.insert(link)
    if let holder = holders.values.first(where: { $0.link == link }) { await end(holder) }
  }

  private func end(_ holder: Holder) async {
    let lease = holder.lease
    // Another caller may have started this, or even finished it.
    guard holders[lease.display]?.lease == lease else { return }
    if holders[lease.display]?.ending == nil {
      holders[lease.display]?.ending = Task { [release] in await release(lease) }
    }
    await holders[lease.display]?.ending?.value
    if holders[lease.display]?.lease == lease { holders[lease.display] = nil }
  }
}
