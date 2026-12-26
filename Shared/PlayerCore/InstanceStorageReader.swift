import Foundation

/// One reader for the Runtime page, including the list of instances. A blocked
/// drive must not occupy more threads each time the app becomes active.
@MainActor
public final class InstanceStorageReader {
  public static let shared = InstanceStorageReader()

  // A refresh of the page can replace its pending request. A confirmation
  // needs its own reply, even if the page closes while it waits.
  private static let removal = InstanceStorageReader()

  private static let rows = InstanceStorageReader()

  package static func usageForRemoval(_ entry: InstanceEntry, state: InstanceState?) async -> InstanceStorage? {
    await removal.usage(entry, state: state)
  }

  package static func usageForRow(_ entry: InstanceEntry) async -> InstanceStorage? {
    await rows.usage(entry, state: nil)
  }

  func usage(_ entry: InstanceEntry, state: InstanceState?) async -> InstanceStorage? {
    guard waiting == nil else { return nil }
    return await withCheckedContinuation { result in
      let request = Request(selected: entry.instance, state: state, list: { _ in }) {
        result.resume(returning: $0.usage)
      }
      measure(entry, request)
    }
  }

  public struct Snapshot: Sendable {
    public let selected: UUID?
    public let state: InstanceState?
    public let usage: InstanceStorage?

    public var canShowBreakdown: Bool {
      guard let state, let usage, let current = state.current, usage.disks[current.number] != nil
      else { return false }
      switch state.kind {
      case .confirmed: return true
      case .pending: return state.previous.map { usage.disks[$0.number] != nil } ?? false
      default: return false
      }
    }
  }

  public static func refreshInterval(running: Bool, visible: Bool) -> Duration? {
    running && visible ? .seconds(60) : nil
  }

  private struct Request {
    let selected: UUID?
    let state: InstanceState?
    let list: @MainActor ([InstanceEntry]) -> Void
    let deliver: @MainActor (Snapshot) -> Void

    @MainActor func finish(_ usage: InstanceStorage?) {
      deliver(Snapshot(selected: selected, state: state, usage: usage))
    }
  }

  private struct Scan {
    let entry: InstanceEntry
    let state: InstanceState?
    // Nil after the deadline. Keep the slot until the file call itself returns.
    var deadline: Task<Void, Never>?
  }

  typealias StartScan = @MainActor (
    InstanceEntry, InstanceState?, @escaping @Sendable (InstanceStorage?) -> Void
  ) -> Void

  private let queue = DispatchQueue(label: "org.local.emulatte.instances", qos: .utility)
  private let store: InstanceStore
  private let startScan: StartScan
  private var listing: Request?
  private var waiting: (entry: InstanceEntry, request: Request)?
  // A live folder and several dated copies can share one UUID.
  private var scans: [String: Scan] = [:]

  init(store: InstanceStore = InstanceStore(), startScan: @escaping StartScan = { entry, state, done in
    DispatchQueue(label: "org.local.emulatte.instance-storage", qos: .utility).async {
      done(InstanceStorage.measure(entry, state: state))
    }
  }) {
    self.store = store
    self.startScan = startScan
  }

  /// Repeated requests share a list read. Deliver it before doing any work on
  /// the disks, so the picker still works if a disk takes too long to answer.
  @discardableResult
  public func refresh(
    selected: UUID?, state: InstanceState?,
    list: @escaping @MainActor ([InstanceEntry]) -> Void = { _ in },
    deliver: @escaping @MainActor (Snapshot) -> Void
  ) -> Bool {
    waiting = nil
    let busy = listing != nil
    listing = Request(selected: selected, state: state, list: list, deliver: deliver)
    guard !busy else { return false }
    queue.async { [store] in
      let entries = store.entries()
      DispatchQueue.main.async { self.listed(entries) }
    }
    return true
  }

  private func listed(_ entries: [InstanceEntry]) {
    guard let request = listing else { return }
    listing = nil
    request.list(entries)
    guard let id = request.selected, let entry = entries.first(where: { $0.instance == id }) else {
      request.finish(nil)
      return
    }
    measure(entry, request)
  }

  // Tests can hold the deadline while a second request arrives.
  var waitForDeadline: @MainActor () async throws -> Void = {
    try await Task.sleep(for: .seconds(10))
  }

  private func measure(_ entry: InstanceEntry, _ request: Request) {
    let id = entry.id
    if let scan = scans[id], scan.deadline == nil {
      request.finish(nil)
      return
    }
    waiting = (entry, request)
    guard scans[id] == nil else { return }
    let deadline = Task {
      // Normal scans take milliseconds. A blocked file system call can outlast
      // this wait, so only its completion releases the slot.
      do { try await waitForDeadline() } catch { return }
      self.scans[id]?.deadline = nil
      if let next = self.waiting, next.entry.id == id {
        self.waiting = nil
        next.request.finish(nil)
      }
    }
    scans[id] = Scan(entry: entry, state: request.state, deadline: deadline)
    startScan(entry, request.state) { [weak self] usage in
      DispatchQueue.main.async { self?.finished(id, usage) }
    }
  }

  private func finished(_ id: String, _ usage: InstanceStorage?) {
    guard let scan = scans.removeValue(forKey: id) else { return }
    scan.deadline?.cancel()
    guard let next = waiting, next.entry.id == id else { return }
    waiting = nil
    if next.entry == scan.entry, next.request.state == scan.state {
      next.request.finish(usage)
    } else {
      measure(next.entry, next.request)
    }
  }
}
