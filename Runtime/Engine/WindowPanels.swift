/// Which launcher has which panel, in the manager.
///
/// macOS frees a launcher's lock as soon as the launcher ends, so another one can
/// take the same panel before anything of the first is closed. Commands and
/// requests of the first can still be on their way then, and nobody can call them
/// back. So a panel changes hands only when all of them have an answer. If one
/// never comes, the panel stays out of use for this run of Android.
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
  /// Panels whose engine commands are overdue.
  private var overdue: Set<Int> = []
  private let reclaimLimit: Duration
  private let onStall: @Sendable (Bool) -> Void
  private let release: @Sendable (WindowLease) async -> Void

  /// `release` ends the lease in the engine and unplugs the panel. It must not
  /// return before the engine has answered or gone.
  ///
  /// An engine that leaves it waiting for `reclaimLimit` has stopped answering.
  /// `onStall` hears that once, and again when everything overdue has been
  /// answered. All unplugs share one connection, so more of them can only queue
  /// behind the first. Handing out other panels meanwhile would use those up too.
  public init(
    reclaimLimit: Duration = LinkLimits.reclaim,
    onStall: @escaping @Sendable (Bool) -> Void = { _ in },
    release: @escaping @Sendable (WindowLease) async -> Void
  ) {
    self.reclaimLimit = reclaimLimit
    self.onStall = onStall
    self.release = release
  }

  /// While true, windows that are open go on, and no new one gets a panel.
  public var isStalled: Bool { !overdue.isEmpty }

  var linkCount: Int { links.count }

  /// Panels that wait for their last window. A new window takes another one.
  public var unavailable: Set<Int> {
    Set(holders.filter { $0.value.ending != nil }.keys)
  }

  /// Every link starts here and ends with `close`.
  public func add(_ link: Link) { links.insert(link) }

  /// Fixes the panel for the life of the link. The caller has checked that the
  /// launcher holds its lock. Throws a `LinkRefusal` if the link has closed or has
  /// another panel, or if the last window hasn't settled in time.
  public func fix(
    _ display: Int, for link: Link, within limit: Duration = LinkLimits.panelSettles
  ) async throws -> WindowLease {
    let deadline = SuspendingClock.now + limit
    while true {
      guard links.contains(link) else { throw LinkRefusal.noPanel }
      // One that has its panel already may ask again.
      if isStalled, lease(of: link) == nil { throw LinkRefusal.engineStalled }
      if let own = lease(of: link) {
        guard own.display == display else { throw LinkRefusal.noPanel }
        return own
      }
      guard let holder = holders[display] else { break }
      // The lock changed hands, so the old window is over even if its exit has
      // not been noticed yet.
      let settled = Pending<Void>()
      Task {
        await end(holder)
        settled.finish(.success(()))
      }
      settled.expire(after: deadline - SuspendingClock.now, "the last window")
      do { try await settled.value() } catch is EngineError {
        throw isStalled ? LinkRefusal.engineStalled : .panelBusy
      }
    }
    lastNumber += 1
    guard let lease = WindowLease(display: display, number: lastNumber) else {
      throw LinkRefusal.noPanel
    }
    holders[display] = Holder(link: link, lease: lease)
    return lease
  }

  /// The lease to name in every record for this link. Nil once it is over.
  public func lease(of link: Link) -> WindowLease? {
    holders.values.first { $0.link == link && $0.ending == nil }?.lease
  }

  /// Runs something for the window that has this lease, and for no later one. The
  /// end of the lease cancels it, and the panel is not free before it has stopped.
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
  ///
  /// The end of the lease cancels the lookup but not the action. Android may have
  /// the request already, and closing the connection would only hide its answer.
  public func run<Found: Sendable, Value: Sendable>(
    for link: Link, looking lookUp: @escaping @Sendable (WindowLease) async throws -> Found,
    then act: @escaping @Sendable (Found) async throws -> Value
  ) async throws -> Value {
    try await run(for: link) { lease in
      let found = try await lookUp(lease)
      guard await self.lease(of: link) == lease else { throw LinkRefusal.noPanel }
      try Task.checkCancellation()
      return try await Task { try await act(found) }.value
    }
  }

  /// The link has closed or its launcher has exited. Returns once its panel is free.
  public func close(_ link: Link) async {
    links.remove(link)
    if let holder = holders.values.first(where: { $0.link == link }) { await end(holder) }
  }

  private func setOverdue(_ display: Int, _ isOverdue: Bool) {
    let before = isStalled
    if isOverdue { overdue.insert(display) } else { overdue.remove(display) }
    if before != isStalled { onStall(isStalled) }
  }

  private func end(_ holder: Holder) async {
    let lease = holder.lease
    // Another caller may have started this, or even finished it.
    guard let current = holders[lease.display], current.lease == lease else { return }
    if current.ending == nil {
      let work = Array(current.work.values)
      holders[lease.display]?.ending = Task { [release] in
        for item in work { item.cancel() }
        for item in work { await item.settled.value }
        let watch = Task { [reclaimLimit] in
          do { try await Task.sleep(for: reclaimLimit, clock: .suspending) } catch { return }
          // The answer can have come while this got its turn.
          if !Task.isCancelled { self.setOverdue(lease.display, true) }
        }
        await release(lease)
        watch.cancel()
        self.setOverdue(lease.display, false)
      }
    }
    await holders[lease.display]?.ending?.value
    if holders[lease.display]?.lease == lease { holders[lease.display] = nil }
  }
}

extension EngineControl {
  /// Releases every touch and unplugs a panel. Returns once the engine has
  /// answered or this connection has ended, and never before, because a command
  /// that was sent can't be called back. True if the engine did it.
  public func unplug(_ display: Int) async -> Bool {
    // The engine finishes each command before it reads the next.
    post(.touch(display: display, contacts: []))
    return await withCheckedContinuation { continuation in
      post(.displayOff(display)) { result in
        if case .success = result {
          continuation.resume(returning: true)
        } else {
          continuation.resume(returning: false)
        }
      }
    }
  }
}
