/// Runs one piece of work for each key and version, and shares its result.
///
/// Work for an older version can finish after work for a newer one. Its caller
/// still gets the result, but it never becomes the one that is kept.
@MainActor
public final class NewestResults<Key: Hashable & Sendable, Value: Sendable> {
  private struct Entry {
    let version: Int64
    let task: Task<Value?, Never>
  }

  private var entries: [Key: Entry] = [:]

  public nonisolated init() {}

  /// `keep` gets the result if nothing newer was asked for meanwhile. Work that
  /// returns nil failed, and the next call tries again.
  public func value(
    for key: Key, version: Int64, keep: (Value) -> Void,
    work: @escaping @MainActor () async -> Value?
  ) async -> Value? {
    if let entry = entries[key], entry.version == version { return await entry.task.value }
    let task = Task { await work() }
    entries[key] = Entry(version: version, task: task)
    let value = await task.value
    guard entries[key]?.task == task else { return value }
    if let value { keep(value) } else { entries[key] = nil }
    return value
  }

  public func forget(_ key: Key) { entries[key] = nil }

  /// Release finished results and cancel work for keys that disappeared.
  public func keep(_ keys: Set<Key>) {
    for (key, entry) in entries where !keys.contains(key) {
      entry.task.cancel()
      entries[key] = nil
    }
  }

  public func removeAll() {
    for entry in entries.values { entry.task.cancel() }
    entries.removeAll()
  }
}
