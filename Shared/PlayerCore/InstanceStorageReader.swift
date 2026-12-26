import Foundation

/// One reader for the Runtime page, including the list of instances. A blocked
/// drive must not occupy more threads each time the app becomes active.
@MainActor
public final class InstanceStorageReader {
  public static let shared = InstanceStorageReader()

  public struct Snapshot: Sendable {
    public let entries: [InstanceEntry]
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

  private struct Request: Equatable, Sendable {
    let selected: UUID?
    let state: InstanceState?
  }

  private let queue = DispatchQueue(label: "org.local.emulatte.instance-storage", qos: .utility)
  private let store: InstanceStore
  private var reading = false
  private var latest: (request: Request, deliver: @MainActor (Snapshot) -> Void)?

  init(store: InstanceStore = InstanceStore()) {
    self.store = store
  }

  /// Repeated requests for the same selection share one scan. When the
  /// selection or engine state changes, only the newest request survives.
  @discardableResult
  public func refresh(
    selected: UUID?, state: InstanceState?, deliver: @escaping @MainActor (Snapshot) -> Void
  ) -> Bool {
    let request = Request(selected: selected, state: state)
    latest = (request, deliver)
    guard !reading else { return false }
    start(request)
    return true
  }

  private func start(_ request: Request) {
    reading = true
    queue.async { [store] in
      let entries = store.entries().filter { $0.instance != nil }
      let entry = entries.first { $0.instance == request.selected }
      let usage = entry.flatMap { InstanceStorage.measure($0, state: request.state) }
      let snapshot = Snapshot(
        entries: entries, selected: request.selected, state: request.state, usage: usage)
      DispatchQueue.main.async {
        guard let next = self.latest else { return }
        if next.request != request {
          self.start(next.request)
          return
        }
        self.reading = false
        self.latest = nil
        next.deliver(snapshot)
      }
    }
  }
}
