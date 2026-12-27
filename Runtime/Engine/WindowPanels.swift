/// Which launcher has which panel, in the manager.
///
/// macOS frees a launcher's lock as soon as the launcher ends, so another one can
/// take the same panel before anything of the first is closed. This keeps the
/// second one waiting until the first one's own work has stopped and the engine
/// has ended its connections.
public actor WindowPanels<Link: Hashable & Sendable> {
  private struct Work {
    let cancel: @Sendable () -> Void
    let settled: Task<Void, Never>
  }

  private struct Holder {
    let link: Link
    let lease: WindowLease
    var work: [Int: Work] = [:]
    /// Set once the lease is over. It finishes when the panel is free again.
    var ending: Task<Void, Never>?
  }

  private var links: Set<Link> = []
  private var holders: [Int: Holder] = [:]
  private var lastNumber: UInt32 = 0
  private var lastWork = 0
  private let workLimit: Duration
  private let release: @Sendable (WindowLease) async -> Void

  /// `release` ends the lease in the engine and unplugs the panel if the
  /// launcher didn't. It has to end by itself, also if the engine stalls. The
  /// panel is free once it returns.
  public init(
    workLimit: Duration = LinkLimits.work, release: @escaping @Sendable (WindowLease) async -> Void
  ) {
    self.workLimit = workLimit
    self.release = release
  }

  var linkCount: Int { links.count }

  /// Every link starts here and ends with `close`.
  public func add(_ link: Link) { links.insert(link) }

  /// Fixes the panel for the life of the link. The caller has checked that the
  /// launcher holds its lock. Nil if the link has another panel, or has closed.
  public func fix(_ display: Int, for link: Link) async -> WindowLease? {
    while true {
      guard links.contains(link) else { return nil }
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

  /// Runs something for the window that has this lease, and for no later one. The
  /// end of the lease cancels it, and the panel is not free before it has stopped
  /// or `workLimit` has passed.
  public func run<Value: Sendable>(
    for link: Link, _ operation: @escaping @Sendable (WindowLease) async throws -> Value
  ) async throws -> Value {
    guard let lease = lease(of: link) else { throw LinkRefusal.noPanel }
    let task = Task { try await operation(lease) }
    lastWork += 1
    let id = lastWork
    holders[lease.display]?.work[id] = Work(
      cancel: { task.cancel() }, settled: Task { _ = await task.result })
    let result = await withTaskCancellationHandler {
      await task.result
    } onCancel: {
      task.cancel()
    }
    if holders[lease.display]?.lease == lease { holders[lease.display]?.work[id] = nil }
    return try result.get()
  }

  /// Looks something up in Android and then acts on it. Android's display IDs
  /// belong to panels, so an answer that came after the lease can name the next
  /// window's. The manager acts on its own connection, where the engine can't
  /// stop that.
  public func run<Found: Sendable, Value: Sendable>(
    for link: Link, looking lookUp: @escaping @Sendable (WindowLease) async throws -> Found,
    then act: @escaping @Sendable (Found) async throws -> Value
  ) async throws -> Value {
    try await run(for: link) { lease in
      let found = try await lookUp(lease)
      guard await self.lease(of: link) == lease else { throw LinkRefusal.noPanel }
      try Task.checkCancellation()
      return try await act(found)
    }
  }

  /// The link has closed or its launcher has exited. Returns once its panel is free.
  public func close(_ link: Link) async {
    links.remove(link)
    if let holder = holders.values.first(where: { $0.link == link }) { await end(holder) }
  }

  private func end(_ holder: Holder) async {
    let lease = holder.lease
    // Another caller may have started this, or even finished it.
    guard let current = holders[lease.display], current.lease == lease else { return }
    if current.ending == nil {
      let work = Array(current.work.values)
      holders[lease.display]?.ending = Task { [release, workLimit] in
        for item in work { item.cancel() }
        if !work.isEmpty {
          await waits(atMost: workLimit) { for item in work { await item.settled.value } }
        }
        await release(lease)
      }
    }
    await holders[lease.display]?.ending?.value
    if holders[lease.display]?.lease == lease { holders[lease.display] = nil }
  }
}
